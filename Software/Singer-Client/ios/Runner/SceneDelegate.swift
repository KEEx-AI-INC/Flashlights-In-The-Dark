import Flutter
import UIKit

/// A single performance scene owns the phone's outputs. Flutter handles its
/// window and Dart lifecycle; native scheduled work must also be cancelled.
final class SceneDelegate: FlutterSceneDelegate {
  private var performance: AppDelegate? {
    UIApplication.shared.delegate as? AppDelegate
  }

  override func sceneDidEnterBackground(_ scene: UIScene) {
    performance?.suspendPerformance()
  }

  override func sceneDidDisconnect(_ scene: UIScene) {
    performance?.suspendPerformance()
  }

  override func sceneDidBecomeActive(_ scene: UIScene) {
    // Reconfigure output only. Cancelled cues must never resume automatically.
    performance?.activatePerformance()
  }
}
