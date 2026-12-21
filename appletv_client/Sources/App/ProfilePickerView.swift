import SwiftUI

/// "Who's watching?" gate for the cinema profile. It is shown when a server
/// has no saved profile token or when the viewer taps the profile button in
/// the home toolbar.
struct ProfilePickerView: View {
    @EnvironmentObject private var library: Library
    @Environment(\.dismiss) private var dismiss
    let allowDismiss: Bool

    private enum Mode {
        case list
        case pin(CinemaProfile)
        case create
    }

    private enum Field: Hashable {
        case pin, name, createPin
    }

    @State private var mode: Mode = .list
    @State private var pin = ""
    @State private var name = ""
    @State private var createPin = ""
    @State private var error: String?
    @State private var working = false
    @FocusState private var focus: Field?

    private var color: Color { Color.cinemaBase }

    var body: some View {
        ZStack {
            OrbitSky().opacity(0.5).ignoresSafeArea()
            VStack(alignment: .leading, spacing: 28) {
                HStack(alignment: .center) {
                    Brand()
                    Spacer()
                    if allowDismiss {
                        Button("取消") { dismiss() }
                            .buttonStyle(CinemaButton())
                            .disabled(working)
                    }
                }
                switch mode {
                case .list:
                    list
                case .pin(let profile):
                    pinEntry(profile)
                case .create:
                    createForm
                }
            }
            .padding(.horizontal, 100).padding(.vertical, 64)
        }
        .onAppear { Task { await library.cinema.refreshProfiles() } }
        .interactiveDismissDisabled(library.cinema.activeProfile == nil)
    }

    private var list: some View {
        VStack(alignment: .leading, spacing: 26) {
            Text("谁在观看？").font(.system(size: 66, weight: .bold))
            Text("每个档案都有独立的播放进度、收藏、稍后观看和观看记录。选择档案后，这台 Apple TV 会自动与其他设备同步。")
                .font(.system(size: 28)).foregroundStyle(.white.opacity(0.72))
                .frame(maxWidth: 1100, alignment: .leading)
            if let error {
                Text(error).font(.system(size: 25)).foregroundStyle(Color.cinemaGold).lineLimit(2)
            }
            if library.cinema.profiles.isEmpty {
                Text("还没有观影档案，先创建一个吧。")
                    .font(.system(size: 30)).foregroundStyle(.white.opacity(0.7)).padding(.top, 20)
            } else {
                ScrollView {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 26), count: 3),
                              alignment: .leading, spacing: 26) {
                        ForEach(library.cinema.profiles) { profile in
                            profileCard(profile)
                        }
                    }
                    .padding(.vertical, 8)
                }
                .frame(maxHeight: 540)
            }
            Button {
                error = nil
                name = ""
                createPin = ""
                working = false
                mode = .create
                focus = .name
            } label: {
                Label("新建观影档案", systemImage: "plus.circle.fill")
            }
            .buttonStyle(CinemaButton(prominent: true))
            .disabled(working)
        }
    }

    private func profileCard(_ profile: CinemaProfile) -> some View {
        Button {
            error = nil
            pin = ""
            if profile.hasPin {
                working = false
                mode = .pin(profile)
                focus = .pin
            } else {
                Task { await unlock(profile.id, pin: nil) }
            }
        } label: {
            HStack(spacing: 20) {
                ZStack {
                    Circle().fill(Color(cinemaHex: profile.color) ?? .cinemaGold)
                    Text(profile.initials)
                        .font(.system(size: 44, weight: .bold))
                        .foregroundStyle(Color.cinemaBase)
                }
                .frame(width: 92, height: 92)
                VStack(alignment: .leading, spacing: 5) {
                    Text(profile.name).font(.system(size: 31, weight: .semibold)).lineLimit(1)
                    Label(profile.hasPin ? "已设置 PIN" : "直接进入",
                          systemImage: profile.hasPin ? "lock.fill" : "arrow.right.circle")
                        .font(.system(size: 22)).foregroundStyle(.white.opacity(0.65))
                }
                Spacer(minLength: 0)
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.white.opacity(0.09), in: RoundedRectangle(cornerRadius: 22))
        }
        .buttonStyle(ProfileCardStyle())
        .disabled(working)
        .accessibilityLabel(profile.name + (profile.hasPin ? "，需要 PIN" : ""))
    }

    private func pinEntry(_ profile: CinemaProfile) -> some View {
        VStack(alignment: .leading, spacing: 26) {
            Button("返回档案列表") {
                error = nil
                working = false
                mode = .list
            }
            .buttonStyle(CinemaButton())
            .disabled(working)
            Text("输入 \(profile.name) 的 PIN").font(.system(size: 58, weight: .bold))
            Text("PIN 仅用于区分家庭成员的观影记录。连续输错 5 次会暂时锁定 60 秒。")
                .font(.system(size: 27)).foregroundStyle(.white.opacity(0.7))
            SecureField("4–8 位数字 PIN", text: $pin)
                .keyboardType(.numberPad)
                .textContentType(.oneTimeCode)
                .font(.system(size: 34))
                .padding(.horizontal, 26).frame(height: 74, alignment: .leading)
                .background(.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 16))
                .focused($focus, equals: .pin)
                .disabled(working)
                .onSubmit { Task { await unlock(profile.id, pin: pin) } }
            if let error {
                Text(error).font(.system(size: 26)).foregroundStyle(Color.cinemaGold)
            }
            Button(working ? "正在解锁…" : "解锁并进入") {
                Task { await unlock(profile.id, pin: pin) }
            }
            .buttonStyle(CinemaButton(prominent: true))
            .disabled(working)
        }
        .onAppear { focus = .pin }
    }

    private var createForm: some View {
        VStack(alignment: .leading, spacing: 24) {
            Button("返回档案列表") {
                error = nil
                working = false
                mode = .list
            }
            .buttonStyle(CinemaButton())
            .disabled(working)
            Text("新建观影档案").font(.system(size: 58, weight: .bold))
            Text("档案名称会显示在“谁在观看？”页面。PIN 可以留空，之后也可以再设置。")
                .font(.system(size: 27)).foregroundStyle(.white.opacity(0.7))
            TextField("档案名称，最多 24 个字符", text: $name)
                .font(.system(size: 34))
                .padding(.horizontal, 26).frame(height: 74, alignment: .leading)
                .background(.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 16))
                .focused($focus, equals: .name)
                .disabled(working)
            SecureField("PIN（可选，4–8 位数字）", text: $createPin)
                .keyboardType(.numberPad)
                .textContentType(.oneTimeCode)
                .font(.system(size: 34))
                .padding(.horizontal, 26).frame(height: 74, alignment: .leading)
                .background(.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 16))
                .focused($focus, equals: .createPin)
                .disabled(working)
            if let error {
                Text(error).font(.system(size: 26)).foregroundStyle(Color.cinemaGold)
            }
            Button(working ? "正在创建…" : "创建并进入") {
                Task { await create() }
            }
            .buttonStyle(CinemaButton(prominent: true))
            .disabled(working)
        }
        .onAppear { focus = .name }
    }

    private func unlock(_ id: String, pin: String?) async {
        guard !working else { return }
        working = true
        defer { working = false }
        error = await library.cinema.unlock(profileId: id, pin: pin)
        if error == nil { dismiss() }
    }

    private func create() async {
        guard !working else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { error = "请输入档案名称。"; return }
        guard trimmed.count <= 24 else { error = "档案名称最多 24 个字符。"; return }
        let pin = createPin.trimmingCharacters(in: .whitespacesAndNewlines)
        if !pin.isEmpty {
            guard pin.count >= 4, pin.count <= 8, pin.allSatisfy({ $0.isASCII && $0.isNumber }) else {
                error = "PIN 必须是 4–8 位数字。"
                return
            }
        }
        working = true
        defer { working = false }
        error = await library.cinema.create(name: trimmed, pin: pin.isEmpty ? nil : pin)
        if error == nil { dismiss() }
    }
}

private struct ProfileCardStyle: ButtonStyle {
    @Environment(\.isFocused) private var focused

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(focused ? Color.cinemaBase : Color.white)
            .background(focused ? Color.white : Color.clear, in: RoundedRectangle(cornerRadius: 22))
            .scaleEffect(focused ? 1.035 : configuration.isPressed ? 0.98 : 1)
            .shadow(color: .black.opacity(focused ? 0.35 : 0), radius: 18, y: 10)
            .animation(.easeOut(duration: 0.16), value: focused)
    }
}

extension Color {
    init?(cinemaHex value: String) {
        let hex = value.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        guard hex.count == 6, let number = Int(hex, radix: 16) else { return nil }
        self.init(red: Double((number >> 16) & 0xff) / 255,
                  green: Double((number >> 8) & 0xff) / 255,
                  blue: Double(number & 0xff) / 255)
    }
}
