//! Common lifetime for the media streams required by CoreDevice HID.
//! The macOS worker closes after each command. iOS can reuse a short burst.
use idevice::core_device::hid::{IndigoHidClient, UniversalHidServiceClient};
use idevice::core_device::{
    CallInfoBlob, DisplayServiceClient, build_screen_audio_offer, build_screen_video_offer,
    build_start_audio_parameters, build_start_video_parameters,
};
use idevice::{ReadWrite, RsdService, rsd::RsdHandshake, tcp::handle::AdapterHandle};
use std::time::Duration;
use tokio::{task::JoinHandle, time::timeout};

const CLIENT_SUPPORTED_FEATURES: u64 = 140;

pub(crate) struct ActiveHidGate {
    media: Media,
    pub(crate) universal: UniversalHidServiceClient<Box<dyn ReadWrite>>,
    pub(crate) indigo: Option<IndigoHidClient<Box<dyn ReadWrite>>>,
}

// Dropping a bare JoinHandle detaches the task. Always cancel the receivers,
// including when the parent future is cancelled during startup or shutdown.
struct Receivers(Vec<JoinHandle<()>>);
impl Drop for Receivers {
    fn drop(&mut self) {
        for task in &self.0 {
            task.abort();
        }
    }
}

struct Media {
    display: DisplayServiceClient<Box<dyn ReadWrite>>,
    receivers: Receivers,
}

async fn confirm_stop<T, E>(
    stop: impl Future<Output = Result<T, E>>,
    budget: Duration,
) -> Result<(), String> {
    match timeout(budget, stop).await {
        Ok(Ok(_)) => Ok(()),
        Ok(Err(_)) => Err("media_stop_unconfirmed".into()),
        Err(_) => Err("media_stop_timeout".into()),
    }
}

// CoreDevice consumes the next reply on this channel. If a video start RPC
// was interrupted, that reply could still belong to the start, not the stop.
async fn rollback_start(
    reason: String,
    video_acknowledged: bool,
    stop: impl Future<Output = Result<(), String>>,
    on_uncertain: impl FnOnce(),
) -> String {
    match stop.await {
        Ok(()) if video_acknowledged => reason,
        result => {
            on_uncertain();
            let detail = result
                .err()
                .unwrap_or_else(|| "media_stop_unconfirmed".into());
            format!("{reason}: {detail}")
        }
    }
}

impl Media {
    async fn stop(mut self) -> Result<(), String> {
        for task in &self.receivers.0 {
            task.abort();
        }
        let result = confirm_stop(self.display.stop_media_stream(), Duration::from_secs(2)).await;
        for task in &mut self.receivers.0 {
            let _ = task.await;
        }
        if let Err(reason) = &result {
            eprintln!("IUA_MEDIA_STOP status={reason}");
        }
        result
    }
}

impl ActiveHidGate {
    pub(crate) async fn open(
        adapter: &mut AdapterHandle,
        handshake: &mut RsdHandshake,
        on_uncertain: impl FnOnce(),
        mut on_video: impl FnMut(&[u8]) + Send + 'static,
    ) -> Result<Self, String> {
        let mut display = DisplayServiceClient::connect_rsd(adapter, handshake)
            .await
            .map_err(|e| format!("display_connect({e})"))?;

        let audio_udp = adapter
            .bind_udp(0)
            .await
            .map_err(|e| format!("bind_audio_udp({e})"))?;
        let video_udp = adapter
            .bind_udp(0)
            .await
            .map_err(|e| format!("bind_video_udp({e})"))?;
        let receiver_ip = adapter.host_ip().to_string();
        let sender_ip = adapter.peer_ip().to_string();

        let call_info = CallInfoBlob {
            call_id: 0,
            client_version: 1,
            device_type: "Mac17,7".into(),
            framework_version: "2205.3.1".into(),
            os_version: "25F71".into(),
            device_name: None,
            audio_device_uid: None,
        };

        let client_session_id = uuid::Uuid::new_v4();
        let audio_call_id = uuid::Uuid::new_v4().to_string().to_uppercase();
        let audio_offer = build_screen_audio_offer(&audio_call_id, &call_info)
            .map_err(|e| format!("audio_offer({e})"))?;
        let audio_params = build_start_audio_parameters(
            &receiver_ip,
            audio_udp.local_port(),
            &sender_ip,
            50000,
            audio_offer,
            CLIENT_SUPPORTED_FEATURES,
            client_session_id,
        );
        let video_call_id = uuid::Uuid::new_v4().to_string().to_uppercase();
        let our_ssrc = uuid::Uuid::new_v4().as_u128() as u32;
        let video_offer = build_screen_video_offer(&video_call_id, &call_info, our_ssrc)
            .map_err(|e| format!("video_offer({e})"))?;
        let video_params = build_start_video_parameters(
            &receiver_ip,
            video_udp.local_port(),
            &sender_ip,
            50001,
            video_offer,
            CLIENT_SUPPORTED_FEATURES,
            1,
            client_session_id,
        );

        // Construct both offers before starting either stream. Only send stopAll
        // after our first start succeeded, never on an unrelated rejected start.
        match timeout(
            Duration::from_secs(4),
            display.start_media_stream(audio_params),
        )
        .await
        {
            Ok(Ok(_)) => {}
            Ok(Err(e)) => {
                // A device refusal is definitive. A broken transport is not.
                if !matches!(
                    &e,
                    idevice::IdeviceError::CoreDevice(
                        idevice::core_device::CoreDeviceError::DeviceError(_)
                    )
                ) {
                    on_uncertain();
                    return Err(format!("start_audio_unconfirmed({e})"));
                }
                return Err(format!("start_audio({e})"));
            }
            Err(_) => {
                on_uncertain();
                return Err("start_audio_timeout_unconfirmed".into());
            }
        }
        let mut media = Media {
            display,
            receivers: Receivers(Vec::new()),
        };
        let mut video_acknowledged = false;
        let startup = timeout(Duration::from_secs(7), async {
            media
                .display
                .start_media_stream(video_params)
                .await
                .map_err(|e| format!("start_video({e})"))?;
            video_acknowledged = true;
            media.receivers.0.push(tokio::spawn(async move {
                while audio_udp.recv().await.is_ok() {}
            }));
            media.receivers.0.push(tokio::spawn(async move {
                while let Ok(dg) = video_udp.recv().await {
                    on_video(&dg.data);
                }
            }));
            tokio::time::sleep(Duration::from_millis(750)).await;
            let universal = UniversalHidServiceClient::connect_rsd(adapter, handshake)
                .await
                .map_err(|e| format!("hid_connect({e})"))?;
            let indigo = IndigoHidClient::connect_rsd(adapter, handshake).await.ok();
            Ok::<_, String>((universal, indigo))
        })
        .await
        .unwrap_or_else(|_| Err("hid_start_timeout".to_string()));
        match startup {
            Ok((universal, indigo)) => Ok(Self {
                media,
                universal,
                indigo,
            }),
            Err(reason) => {
                Err(rollback_start(reason, video_acknowledged, media.stop(), on_uncertain).await)
            }
        }
    }

    pub(crate) async fn close(self) -> Result<(), String> {
        self.media.stop().await
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn only_acknowledged_stops_succeed() {
        tokio::runtime::Builder::new_current_thread()
            .enable_time()
            .build()
            .unwrap()
            .block_on(async {
                let d = Duration::from_millis(20);
                assert!(confirm_stop(async { Ok::<_, ()>(()) }, d).await.is_ok());
                assert_eq!(
                    confirm_stop(async { Err::<(), _>(()) }, d)
                        .await
                        .unwrap_err(),
                    "media_stop_unconfirmed"
                );
                assert_eq!(
                    confirm_stop(std::future::pending::<Result<(), ()>>(), d)
                        .await
                        .unwrap_err(),
                    "media_stop_timeout"
                );
            });
    }

    #[test]
    fn partial_start_always_stops_and_a_late_reply_cannot_confirm_cleanup() {
        tokio::runtime::Builder::new_current_thread()
            .build()
            .unwrap()
            .block_on(async {
                for (video_ack, stop_ack) in
                    [(true, true), (true, false), (false, true), (false, false)]
                {
                    let mut called = 0;
                    let mut warned = false;
                    let result = rollback_start(
                        "startup_failed".into(),
                        video_ack,
                        async {
                            called += 1;
                            if stop_ack {
                                Ok(())
                            } else {
                                Err("media_stop_timeout".into())
                            }
                        },
                        || warned = true,
                    )
                    .await;
                    assert_eq!(called, 1);
                    assert_eq!(warned, !(video_ack && stop_ack));
                    assert_eq!(result.contains("media_stop"), warned);
                }
            });
    }

    #[test]
    fn cancelling_startup_aborts_receivers() {
        tokio::runtime::Builder::new_current_thread()
            .enable_time()
            .build()
            .unwrap()
            .block_on(async {
                let (tx, rx) = tokio::sync::oneshot::channel::<()>();
                let task = tokio::spawn(async move {
                    let _tx = tx;
                    std::future::pending::<()>().await;
                });
                drop(Receivers(vec![task]));
                tokio::task::yield_now().await;
                assert!(timeout(Duration::from_secs(1), rx).await.unwrap().is_err());
            });
    }
}
