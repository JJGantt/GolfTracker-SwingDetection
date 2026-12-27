import SwiftUI
import SwiftData
import CoreMotion
import WatchKit

/// The system relaunches the app after a crash in the middle of a workout and
/// hands the session back here.
final class WatchAppDelegate: NSObject, WKApplicationDelegate {
    func handleActiveWorkoutRecovery() {
        Task { @MainActor in await WorkoutManager.shared.recoverWorkout() }
    }
}

@main
struct GolfTrackerWatchApp: App {
    @WKApplicationDelegateAdaptor private var delegate: WatchAppDelegate
    // These singletons manage their own lifetime — @ObservedObject is correct here.
    @ObservedObject private var connectivity = WatchConnectivityManager.shared
    private let locationManager = LocationManager.shared
    @ObservedObject private var swingDetector = SwingDetectionManager.shared
    @AppStorage("hasSeenWatchOnboarding") private var hasSeenWatchOnboarding = false
    @Environment(\.scenePhase) private var scenePhase

    /// Same SwiftData schema as the iOS app — Realtime sync from Supabase will
    /// populate this container with the user's rounds/clubs/etc.
    let modelContainer: ModelContainer = {
        let schema = Schema([
            Course.self, Hole.self, Round.self, Stroke.self, Target.self,
            ClubData.self, ClubTypeData.self, ClubSet.self
        ])
        do {
            return try ModelContainer(for: schema)
        } catch {
            fatalError("Failed to create ModelContainer: \(error)")
        }
    }()

    init() {
        CrashReporter.shared.start()

        // configure() needs to happen before singletons access the container.
        WatchDataStore.shared.configure(container: modelContainer)
        RealtimeSync.shared.configure(container: modelContainer)
        // Realtime is round-scoped — ActiveRoundView starts/stops it.

        // Cross-device GPS sim — subscribes to user_test_state and pushes
        // inbound coords into LocationManager so all GPS consumers respond
        // as if it were a real fix.
        Task { @MainActor in TestModeService.shared.start() }
    }

    var body: some Scene {
        WindowGroup {
            if !hasSeenWatchOnboarding {
                WatchOnboardingView(hasSeenWatchOnboarding: $hasSeenWatchOnboarding)
            } else if swingDetector.motionAuthStatus == .denied || swingDetector.motionAuthStatus == .restricted {
                MotionAuthDeniedView()
            } else {
                ContentView()
            }
        }
        .modelContainer(modelContainer)
        .onChange(of: scenePhase) { _, newPhase in
            CrashReporter.shared.setInFront(newPhase == .active)
            LocationManager.shared.setInFront(newPhase != .background)
            if newPhase == .active {
                ClientEventLogger.flush()
                SupabaseSync.shared.flush()
                LocationManager.shared.flushPathUploads()
                SupabaseUploader.shared.flush()
                // A new account's clubs are created by the phone at sign-in,
                // which can be after this watch first looked for them.
                if WatchDataStore.shared.availableClubs.isEmpty { WatchDataStore.shared.hydrateClubsFromSupabase() }
                swingDetector.checkAndRequestMotionAuthorization()
                // Finish any elevation fold-in that got cut off by an app
                // suspension at round end.
                Task { await ElevationFoldIn.retryPending() }
            } else if newPhase == .inactive || newPhase == .background {
                ClientEventLogger.log("app.willResignActive", detail: [
                    "sessionId": .string(CrashReporter.shared.sessionId)
                ])
            }
        }
    }
}

struct MotionAuthDeniedView: View {
    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundColor(.red)
                .font(.title2)

            Text("Motion Access Denied")
                .font(.headline)
                .multilineTextAlignment(.center)

            Text("Swing detection requires motion permission. On your iPhone go to Watch app > Privacy > Motion & Fitness and enable access.")
                .font(.caption2)
                .multilineTextAlignment(.center)
                .foregroundColor(.secondary)

            Button("Re-check") {
                SwingDetectionManager.shared.checkAndRequestMotionAuthorization()
            }
            .buttonStyle(.borderedProminent)
            .tint(.orange)
        }
        .padding()
    }
}
