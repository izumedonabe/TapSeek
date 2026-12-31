//! Identical key mapping, timing and modifier cleanup on both drivers.
use idevice::core_device::hid::{ButtonState, IndigoHidClient};
use idevice::{IdeviceError, ReadWrite};
use tokio::time::{Duration, sleep};

const KEY_COMMAND: u64 = 0xE3;
const KEY_LEFT_SHIFT: u64 = 0xE1;

pub(crate) fn ascii_to_hid_usage(c: char) -> Option<(u64, bool)> {
    Some(match c {
        'a'..='z' => (0x04 + (c as u64 - 'a' as u64), false),
        'A'..='Z' => (0x04 + (c as u64 - 'A' as u64), true),
        '1'..='9' => (0x1E + (c as u64 - '1' as u64), false),
        '0' => (0x27, false),
        '\n' | '\r' => (0x28, false),
        '\t' => (0x2B, false),
        ' ' => (0x2C, false),
        '!' => (0x1E, true),
        '@' => (0x1F, true),
        '#' => (0x20, true),
        '$' => (0x21, true),
        '%' => (0x22, true),
        '^' => (0x23, true),
        '&' => (0x24, true),
        '*' => (0x25, true),
        '(' => (0x26, true),
        ')' => (0x27, true),
        '-' => (0x2D, false),
        '_' => (0x2D, true),
        '=' => (0x2E, false),
        '+' => (0x2E, true),
        '[' => (0x2F, false),
        '{' => (0x2F, true),
        ']' => (0x30, false),
        '}' => (0x30, true),
        '\\' => (0x31, false),
        '|' => (0x31, true),
        ';' => (0x33, false),
        ':' => (0x33, true),
        '\'' => (0x34, false),
        '"' => (0x34, true),
        '`' => (0x35, false),
        '~' => (0x35, true),
        ',' => (0x36, false),
        '<' => (0x36, true),
        '.' => (0x37, false),
        '>' => (0x37, true),
        '/' => (0x38, false),
        '?' => (0x38, true),
        _ => return None,
    })
}

// Reject the entire operation before dispatch if any scalar cannot be encoded.
pub(crate) fn encode(text: &str) -> Option<Vec<(u64, bool)>> {
    text.chars().map(ascii_to_hid_usage).collect()
}

// Even a failed send can have reached the keyboard. Attempt key-up for
// every attempted key-down before returning the first error.
async fn command_with<E>(
    mut send: impl AsyncFnMut(u64, ButtonState) -> Result<(), E>,
    key: u64,
) -> Result<(), E> {
    let press = send(KEY_COMMAND, ButtonState::Down).await;
    let action = if press.is_ok() {
        sleep(Duration::from_millis(16)).await;
        let down = send(key, ButtonState::Down).await;
        sleep(Duration::from_millis(24)).await;
        let up = send(key, ButtonState::Up).await;
        sleep(Duration::from_millis(16)).await;
        down.and(up)
    } else {
        press
    };
    let release = send(KEY_COMMAND, ButtonState::Up).await;
    action.and(release)
}

pub(crate) async fn command(
    hid: &mut IndigoHidClient<Box<dyn ReadWrite>>,
    key: u64,
) -> Result<(), IdeviceError> {
    command_with(async |key, state| hid.send_keyboard(key, state).await, key).await
}

pub(crate) async fn send(
    hid: &mut IndigoHidClient<Box<dyn ReadWrite>>,
    keys: Vec<(u64, bool)>,
) -> Result<(), IdeviceError> {
    for (usage, shift) in keys {
        if shift {
            if let Err(err) = hid.send_keyboard(KEY_LEFT_SHIFT, ButtonState::Down).await {
                let _ = hid.send_keyboard(KEY_LEFT_SHIFT, ButtonState::Up).await;
                return Err(err);
            }
        }
        let down = hid.send_keyboard(usage, ButtonState::Down).await;
        sleep(Duration::from_millis(16)).await;
        let up = hid.send_keyboard(usage, ButtonState::Up).await;
        let release = if shift {
            hid.send_keyboard(KEY_LEFT_SHIFT, ButtonState::Up).await
        } else {
            Ok(())
        };
        down?;
        up?;
        release?;
        sleep(Duration::from_millis(12)).await;
    }
    sleep(Duration::from_millis(40)).await;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn command_releases_modifiers_and_reports_each_failure() {
        use ButtonState::{Down, Up};
        tokio::runtime::Builder::new_current_thread()
            .enable_time()
            .build()
            .unwrap()
            .block_on(async {
                for fail in 1usize..=5 {
                    let mut events = Vec::new();
                    let res = command_with(
                        async |key, state| {
                            events.push((key, state));
                            if events.len() == fail {
                                Err(fail)
                            } else {
                                Ok(())
                            }
                        },
                        0x19,
                    )
                    .await;
                    assert_eq!(res, if fail <= 4 { Err(fail) } else { Ok(()) });
                    if fail == 1 {
                        assert_eq!(events, [(KEY_COMMAND, Down), (KEY_COMMAND, Up)]);
                    } else {
                        assert_eq!(
                            events,
                            [
                                (KEY_COMMAND, Down),
                                (0x19, Down),
                                (0x19, Up),
                                (KEY_COMMAND, Up)
                            ]
                        );
                    }
                }
            });
    }

    #[test]
    fn preserves_spaces_and_never_silently_skips_characters() {
        let keys = encode(" Apple Intelligence ").unwrap();
        assert_eq!(keys.len(), 20);
        for i in [0, 6, 19] {
            assert_eq!(keys[i], (0x2c, false));
        }
        assert_eq!(keys[1], (4, true));
        assert_eq!(encode("a中b"), None);
        assert_eq!(encode("a\0b"), None);
    }
}
