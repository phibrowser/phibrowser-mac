// Copyright 2026 Phinomenon Inc.
//
// The two constants of the app's legacy store that the kept schema models'
// migration plan names (`TabDataModel.swift`), for the hostless package only:
// the package links the models and their plan to make and read synthetic
// legacy stores, not the store type itself (`Sources/LocalStorage/LocalStore.swift`
// and `LocalStore+Space.swift` hold the same values).
enum LocalStore {
    static let defaultProfileId = "Default"
    static let defaultSpaceId = "default-space"
}
