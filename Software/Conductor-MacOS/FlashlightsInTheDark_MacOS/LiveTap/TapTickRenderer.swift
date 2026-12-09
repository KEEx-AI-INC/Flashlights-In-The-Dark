import Foundation
#if canImport(AVFoundation)
import AVFoundation
#endif

/// Deterministic, short, gently enveloped PCM. Constructed once at silent preparation.
/// This is a monitor click, not a score asset and never sent to a network endpoint.
enum TapTickPCM {
    static let sampleRate=48_000
    static let frameCount=960 // 20 ms; actual hardware/acoustic latency is unmeasured.
    static func samples()->[Int16] {
        (0..<frameCount).map { index in
            let t=Double(index)/Double(sampleRate)
            let attack=min(1,Double(index)/72) // 1.5 ms raised-cosine attack.
            let release=min(1,Double(frameCount-1-index)/720)
            let envelope=pow(sin(attack * .pi/2),2)*pow(sin(release * .pi/2),2)
            let phase=2 * Double.pi * (1_700*t-8_000*t*t)
            return Int16((0.32*envelope*sin(phase)*Double(Int16.max)).rounded())
        }
    }
    static func wavData()->Data {
        let pcm=samples();let bytes=UInt32(pcm.count*2)
        var data=Data();data.reserveCapacity(Int(bytes)+44)
        func text(_ value:String){data.append(contentsOf:value.utf8)}
        func u16(_ value:UInt16){data.append(UInt8(truncatingIfNeeded:value));data.append(UInt8(truncatingIfNeeded:value>>8))}
        func u32(_ value:UInt32){u16(UInt16(truncatingIfNeeded:value));u16(UInt16(truncatingIfNeeded:value>>16))}
        text("RIFF");u32(36+bytes);text("WAVEfmt ");u32(16);u16(1);u16(1)
        u32(UInt32(sampleRate));u32(UInt32(sampleRate*2));u16(2);u16(16)
        text("data");u32(bytes);for sample in pcm {u16(UInt16(bitPattern:sample))}
        return data
    }
}

struct NativeTapCommandReceipt {
    let nativeAccepted:Bool
    let commandAt:Double?
    let returnedAt:Double?
    let outcome:String
    let needsStop:Bool
}
protocol NativeTapVoice:AnyObject {
    var isPlaying:Bool {get}
    var currentTime:TimeInterval {get set}
    var volume:Float {get set}
    func play()->Bool
}
/// Production-shared command boundary. Permission is checked again AFTER every
/// potentially blocking preparatory getter/setter and immediately before play().
/// No command timestamp exists for mute, cancellation or stale-work rejection.
enum NativeTapCommand {
    static func perform(voice:NativeTapVoice,volume:Float,clock:()->Double,
                        permitted:()->Bool,routeMatches:()->Bool)->NativeTapCommandReceipt {
        func refused(_ text:String,_ fault:Bool=false)->NativeTapCommandReceipt {
            .init(nativeAccepted:false,commandAt:nil,returnedAt:nil,outcome:text,needsStop:fault)
        }
        guard volume.isFinite,(0...1.0).contains(volume) else{return refused("invalid monitor gain",true)}
        guard permitted() else{return refused("monitor cancelled or stale before native preparation")}
        guard volume>0 else{return refused("muted genuine event; no native play command")}
        let routeOkay=routeMatches()
        guard permitted() else{return refused("monitor cancelled or stale after route read")}
        guard routeOkay else{return refused("monitor route mismatch",true)}
        let alreadyPlaying=voice.isPlaying
        guard permitted() else{return refused("monitor cancelled or stale after playing-state read")}
        guard !alreadyPlaying else{return refused("monitor voice is still occupied",true)}
        voice.currentTime=0
        guard permitted() else{return refused("monitor cancelled or stale after source reset")}
        voice.volume=volume
        guard permitted() else{return refused("monitor cancelled or stale before actual play command")}
        let commandAt=clock()
        let accepted=voice.play()
        let returnedAt=clock()
        return .init(nativeAccepted:accepted,commandAt:commandAt,returnedAt:returnedAt,
            outcome:accepted ? "native player.play() returned accepted; acoustic onset unmeasured":"native player.play() returned rejected",
            needsStop:!accepted)
    }
}

#if canImport(AVFoundation)
extension AVAudioPlayer:NativeTapVoice {}
/// Owned exclusively by MacAudioRenderer's lock. No dispatch, timer, inference,
/// disk I/O, engine construction or buffer creation occurs in play().
final class TapTickRenderer {
    private let voices:[AVAudioPlayer]
    private let deviceUID:String
    private var nextVoice=0
    init(deviceUID:String)throws {
        self.deviceUID=deviceUID
        let pcm=TapTickPCM.wavData()
        var prepared:[AVAudioPlayer]=[]
        var committed=false
        defer{if !committed{for player in prepared{player.volume=0;player.stop()}}}
        for _ in 0..<2 {
            let voice=try AVAudioPlayer(data:pcm,fileTypeHint:AVFileType.wav.rawValue)
            voice.currentDevice=deviceUID;voice.volume=0;voice.numberOfLoops=0
            guard voice.prepareToPlay(),abs(voice.duration-0.020)<0.001,
                  voice.currentDevice==deviceUID else {
                for existing in prepared {existing.stop()};voice.stop()
                throw NSError(domain:"TapTickPrepare",code:1,userInfo:[NSLocalizedDescriptionKey:"Silent laptop tap-monitor preparation failed"])
            }
            prepared.append(voice)
        }
        voices=prepared;committed=true
    }
    var deviceUIDReadbacks:[String] {voices.map{$0.currentDevice ?? ""}}
    var anyPlaying:Bool {voices.contains(where:{$0.isPlaying})}
    var routeMatches:Bool {voices.allSatisfy{$0.currentDevice==deviceUID}}
    /// Actual AVAudioPlayer.play timestamps, not wrapper-entry timings. A muted
    /// event retains registration but has no native command or accepted-play claim.
    func play(volume:Float,clock:()->Double,permitted:()->Bool)->NativeTapCommandReceipt {
        let player=voices[nextVoice]
        let result=NativeTapCommand.perform(voice:player,volume:volume,clock:clock,permitted:permitted,routeMatches:{self.routeMatches})
        if result.commandAt != nil{nextVoice=(nextVoice+1)%voices.count}
        return result
    }
    func stop(){for voice in voices{voice.volume=0;voice.stop()}}
}
#endif
