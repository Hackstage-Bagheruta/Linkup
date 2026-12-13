import SwiftUI

/// First-launch screen asking for the display name carried in IDENTITY and the pairing QR (LOW-8).
struct UsernameOnboardingView: View {
    @EnvironmentObject private var appState: AppState

    @State private var nameInput: String = ""
    @State private var errorText: String?
    @FocusState private var fieldFocused: Bool

    private var byteCount: Int { UsernameValidator.byteCount(nameInput) }

    private var validation: Result<String, UsernameValidationError> {
        UsernameValidator.validate(nameInput)
    }

    private var isValid: Bool {
        if case .success = validation { return true }
        return false
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 20) {
                Image(systemName: "person.crop.circle.badge.plus")
                    .font(.system(size: 56))
                    .foregroundStyle(LUColor.violet)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 24)

                // REDESIGN-3: white heading + one green word; pink stays on the person icon only.
                LUHeading(lead: "Choose a", highlight: "username", trail: "others will see")
                .multilineTextAlignment(.leading)

                VStack(alignment: .leading, spacing: 6) {
                    TextField("Username", text: $nameInput)
                        .textFieldStyle(.roundedBorder)
                        .textInputAutocapitalization(.words)
                        .autocorrectionDisabled()
                        .submitLabel(.continue)
                        .focused($fieldFocused)
                        .onSubmit(save)
                        .onChange(of: nameInput) { _ in errorText = nil }

                    HStack {
                        if let errorText {
                            Text(errorText)
                                .font(.caption)
                                .foregroundStyle(LUColor.alert)
                        } else if byteCount > UsernameValidator.maxBytes, case .success(let shortened) = validation {
                            Text("Choose a shorter name. It would show as “\(shortened)”.")
                                .font(.caption)
                                .foregroundStyle(LUColor.alert)
                        }
                        Spacer()
                        #if DEBUG
                        // 30f6662a: the byte counter is a developer detail; release only says "Choose a shorter name".
                        Text("\(byteCount)/\(UsernameValidator.maxBytes) B")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(byteCount > UsernameValidator.maxBytes ? LUColor.alert : LUColor.textSecondary)
                        #endif
                    }
                }

                Label(
                    "Names aren't unique or checked. Friends are added by scanning their LinkUp code.",
                    systemImage: "info.circle"
                )
                .font(.footnote)
                .foregroundStyle(LUColor.textSecondary)

                Spacer()

                // Green primary pill with a black label (was white on green, 1.37:1).
                Button(action: save) {
                    Text("Continue")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                }
                .pillButton(primary: true)
                .disabled(!isValid)
            }
            .padding()
            .background(LUColor.background.ignoresSafeArea())
            .luGlow() // the one glow on this screen: pink, behind the person icon
            .tint(LUColor.accent)
            .navigationTitle("Welcome to LinkUp")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear { fieldFocused = true }
        }
    }

    private func save() {
        switch appState.completeUsernameOnboarding(nameInput) {
        case .success:
            errorText = nil
        case .failure(let error):
            errorText = error.message
        }
    }
}
