import TaskShellCore

func credentialStore(for storage: SecretStorage) -> any SecretStoring {
    switch storage {
    case .sunShell:
        // This is an explicit local-vault read. Do not migrate a Keychain item
        // behind the user's back when they selected one storage location.
        return ApplicationSecretStore(legacy: nil)
    case .keychain:
        return KeychainSecretStore()
    }
}

func alternateCredentialStore(for storage: SecretStorage) -> any SecretStoring {
    credentialStore(for: storage == .sunShell ? .keychain : .sunShell)
}
