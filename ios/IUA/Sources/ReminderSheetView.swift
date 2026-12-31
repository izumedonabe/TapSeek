import AgentCore
import SwiftUI

/// Clean Apple-native reminder creation sheet adhering strictly to iOS HIG Form ergonomics.
struct NewReminderView: View {
  @Environment(\.dismiss) private var dismiss
  @State private var title = ""
  @State private var date = Date.now.addingTimeInterval(3600)
  @State private var status = ""
  @State private var statusColor: Color = HarnessTheme.accent
  @State private var busy = false
  @State private var finished = false
  @State private var id = UUID()

  private var trimmedTitle: String {
    title.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  var body: some View {
    NavigationStack {
      Form {
        Section {
          TextField("例如：核对机票或准备会议材料", text: $title)
            .disabled(busy || finished)

          DatePicker("提醒时间", selection: $date, in: Date.now...)
            .disabled(busy || finished)
        } header: {
          Text("提醒详情")
        } footer: {
          Text("仅写入系统提醒事项中的「\(Local.reminderScopeName)」清单，写入后自动读回核对。")
        }

        Section("快捷时间") {
          Button("1 小时后") {
            Haptics.tap()
            date = Date.now.addingTimeInterval(3600)
            setStatus("已设为 1 小时后。", color: HarnessTheme.accent)
          }
          .disabled(busy || finished)

          Button("明早 08:30") {
            Haptics.tap()
            date = tomorrowAt(hour: 8, minute: 30)
            setStatus("已设为明天 08:30。", color: HarnessTheme.accent)
          }
          .disabled(busy || finished)

          Button("读取「\(Local.calendarScopeName)」明日首节课前 30 分钟") {
            Haptics.tap()
            loadTomorrowCourse()
          }
          .disabled(busy || finished)
        }

        Section {
          Button {
            submitReminder()
          } label: {
            HStack {
              Spacer()
              if busy {
                ProgressView()
                  .controlSize(.small)
                  .padding(.trailing, 6)
              }
              Text(finished ? "已完成写入" : "写入「\(Local.reminderScopeName)」并核对")
                .fontWeight(.semibold)
              Spacer()
            }
          }
          .disabled(busy || finished || trimmedTitle.isEmpty || date <= .now)
        } footer: {
          Text("日历授权可跳过；提醒读回需要系统提醒事项完整访问权限。未授权时自动保存为本机草稿。")
        }

        if !status.isEmpty {
          Section("回执状态") {
            Text(status)
              .font(.subheadline)
              .foregroundStyle(statusColor)
              .textSelection(.enabled)
          }
        }
      }
      .scrollDismissesKeyboard(.interactively)
      .navigationTitle("新建提醒")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .topBarTrailing) {
          Button(finished ? "完成" : "关闭") {
            Haptics.tap()
            dismiss()
          }
          .fontWeight(.semibold)
          .disabled(busy)
          .accessibilityIdentifier("reminder.close")
        }
      }
      .interactiveDismissDisabled(busy)
    }
  }

  private func tomorrowAt(hour: Int, minute: Int) -> Date {
    let cal = Calendar.current
    let tomorrow = cal.date(byAdding: .day, value: 1, to: .now) ?? .now.addingTimeInterval(86400)
    return cal.date(bySettingHour: hour, minute: minute, second: 0, of: tomorrow) ?? tomorrow
  }

  private func loadTomorrowCourse() {
    busy = true
    Task {
      defer { busy = false }
      do {
        date = try await DeviceTools().tomorrow()
        setStatus("已读取「\(Local.calendarScopeName)」明日首节课时间。", color: HarnessTheme.success)
        Haptics.success()
      } catch {
        setStatus(error.localizedDescription, color: HarnessTheme.warning)
        Haptics.warning()
      }
    }
  }

  private func submitReminder() {
    busy = true
    let ticket = Ticket(id: id, title: trimmedTitle, date: date, test: false)
    Task {
      defer { busy = false }
      do {
        let result = try await DeviceTools().prepare(ticket)
        finished = true
        if result.state == .draft {
          setStatus("未授权提醒事项，已保存为本机草稿。", color: HarnessTheme.warning)
        } else {
          setStatus("\(result.statusLabel) · \(result.evidence)", color: HarnessTheme.success)
        }
        Haptics.success()
      } catch {
        setStatus(error.localizedDescription, color: HarnessTheme.danger)
        Haptics.warning()
      }
    }
  }

  private func setStatus(_ text: String, color: Color) {
    withAnimation(.easeOut(duration: 0.2)) {
      status = text
      statusColor = color
    }
  }
}
