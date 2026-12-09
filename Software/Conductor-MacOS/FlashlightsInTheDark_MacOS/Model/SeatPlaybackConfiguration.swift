import Foundation

struct SeatPlaybackConfiguration: Codable, Equatable {
    var spatialLaneOverride: SpatialLightLane? = nil
    var smartphoneRole: String? = nil
    var electronicsRoute = "default"
    var master = 1.0
    var electronics = 1.0
    var primers = 1.0
    var primersEnabled = true
    var lightsEnabled = true
    var audioOffsetMs = 0.0
    var lightOffsetMs = 0.0
}
