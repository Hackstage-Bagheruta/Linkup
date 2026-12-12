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
                    .foregroundStyle(.tint)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 24)

                Text("Choose a username others will see")
                    .font(.title2.weight(.semibold))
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
                                .foregroundStyle(.red)
                        } else if byteCount > UsernameValidator.maxBytes, case .success(let shortened) = validation {
                            Text("Will be shortened to “\(shortened)”")
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
                        Spacer()
                        Text("\(byteCount)/\(UsernameValidator.maxBytes) B")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(byteCount > UsernameValidator.maxBytes ? .orange : .secondary)
                    }
                }

                Label(
                    "Names aren't unique or verified — friends are identified by the QR code.",
                    systemImage: "info.circle"
                )
                .font(.footnote)
                .foregroundStyle(.secondary)

                Spacer()

                Button(action: save) {
                    Text("Continue")
                        .fontWeight(.semibold)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(!isValid)
            }
            .padding()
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
