import Foundation
import CoreAudio

/// Read-only discovery. Never changes the OS default, format, volume or permissions.
struct AudioOutputDevice:Identifiable,Equatable,Codable {
    // USB engine suffixes identify input/output interfaces, not a supported model.
    // Eligibility is model-based; resolve/matches and the native lease pin the exact live UID.
    static let ktUIDPrefix="AppleUSBAudioEngine:KTMicro:KT USB Audio:"
    let id:UInt32
    let uid:String
    let name:String
    let channels:Int
    let sampleRate:Double
    let alive:Bool
    let transport:UInt32
    var supported:Bool {(transport==kAudioDeviceTransportTypeBuiltIn && name.lowercased().contains("speaker")) || (transport==kAudioDeviceTransportTypeUSB && name=="KT USB Audio" && uid.hasPrefix(Self.ktUIDPrefix))}
    var usable:Bool {supported && id != 0 && !uid.isEmpty && alive && channels>=2 && sampleRate.isFinite && sampleRate>0}
    var label:String {"\(name) • \(channels) ch • \(Int(sampleRate)) Hz"}
    static func matches(_ expected:Self,_ actual:Self?)->Bool {
        guard let actual,expected.usable,actual.usable else{return false}
        return expected.id==actual.id && expected.uid==actual.uid && expected.channels==actual.channels && expected.sampleRate==actual.sampleRate && expected.transport==actual.transport
    }
}
enum AudioOutputDevices {
    private static func address(_ selector:AudioObjectPropertySelector,_ scope:AudioObjectPropertyScope=kAudioObjectPropertyScopeGlobal)->AudioObjectPropertyAddress {
        .init(mSelector:selector,mScope:scope,mElement:kAudioObjectPropertyElementMain)
    }
    private static func string(_ id:UInt32,_ selector:AudioObjectPropertySelector)->String? {
        var a=address(selector),value:Unmanaged<CFString>?;var bytes=UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id,&a,0,nil,&bytes,&value)==noErr else{return nil}
        return value?.takeRetainedValue() as String?
    }
    private static func alive(_ id:UInt32)->Bool {
        var a=address(kAudioDevicePropertyDeviceIsAlive),value:UInt32=0,bytes=UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(id,&a,0,nil,&bytes,&value)==noErr && value==1
    }
    static func read(_ id:UInt32)->AudioOutputDevice? {
        guard id != 0,let uid=string(id,kAudioDevicePropertyDeviceUID),!uid.isEmpty,let name=string(id,kAudioObjectPropertyName) else{return nil}
        var a=address(kAudioDevicePropertyStreamConfiguration,kAudioDevicePropertyScopeOutput),bytes:UInt32=0
        guard AudioObjectGetPropertyDataSize(id,&a,0,nil,&bytes)==noErr,bytes>=MemoryLayout<AudioBufferList>.size,bytes<=1_048_576 else{return nil}
        let raw=UnsafeMutableRawPointer.allocate(byteCount:Int(bytes),alignment:MemoryLayout<AudioBufferList>.alignment);defer{raw.deallocate()}
        guard AudioObjectGetPropertyData(id,&a,0,nil,&bytes,raw)==noErr else{return nil}
        let buffers=UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to:AudioBufferList.self))
        let channels=buffers.reduce(0){$0+Int($1.mNumberChannels)}
        guard channels>0 else{return nil}
        var rateAddress=address(kAudioDevicePropertyNominalSampleRate),rate=0.0,rateBytes=UInt32(MemoryLayout<Double>.size)
        guard AudioObjectGetPropertyData(id,&rateAddress,0,nil,&rateBytes,&rate)==noErr else{return nil}
        var ta=address(kAudioDevicePropertyTransportType),transport:UInt32=0,tbytes=UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(id,&ta,0,nil,&tbytes,&transport)==noErr else{return nil}
        return .init(id:id,uid:uid,name:name,channels:channels,sampleRate:rate,alive:alive(id),transport:transport)
    }
    static func list()->[AudioOutputDevice] {
        var a=address(kAudioHardwarePropertyDevices),bytes:UInt32=0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject),&a,0,nil,&bytes)==noErr,bytes>0,bytes<=1_048_576 else{return []}
        var ids=[UInt32](repeating:0,count:Int(bytes)/MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject),&a,0,nil,&bytes,&ids)==noErr else{return []}
        return ids.compactMap(read).sorted{$0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending}
    }
    static func resolve(uid:String)->AudioOutputDevice? {
        guard !uid.isEmpty else{return nil};let found=list().filter{$0.uid==uid};return found.count==1 ? found[0]:nil
    }
    static func matches(_ device:AudioOutputDevice)->Bool {AudioOutputDevice.matches(device,read(device.id))}
}

/// Property callbacks invalidate a lease BEFORE cleanup. Retired leases cannot
/// stop a later preparation. Listeners do not prove acoustic silence.
final class AudioOutputLease {
    let id=UUID()
    let device:AudioOutputDevice
    private let lock=NSLock()
    private var valid=true
    private let queue=DispatchQueue(label:"flashlights.output-route-events",qos:.userInteractive)
    private var listeners:[(UInt32,AudioObjectPropertyAddress,AudioObjectPropertyListenerBlock)]=[]
    init(device:AudioOutputDevice,onChange:@escaping(UUID)->Void)throws {
        self.device=device
        let properties:[(UInt32,AudioObjectPropertySelector,AudioObjectPropertyScope)]=[
            (AudioObjectID(kAudioObjectSystemObject),kAudioHardwarePropertyDevices,kAudioObjectPropertyScopeGlobal),
            (device.id,kAudioDevicePropertyDeviceIsAlive,kAudioObjectPropertyScopeGlobal),
            (device.id,kAudioDevicePropertyDeviceUID,kAudioObjectPropertyScopeGlobal),
            (device.id,kAudioDevicePropertyNominalSampleRate,kAudioObjectPropertyScopeGlobal),
            (device.id,kAudioDevicePropertyStreamConfiguration,kAudioDevicePropertyScopeOutput)]
        for (object,selector,scope) in properties {
            var a=AudioObjectPropertyAddress(mSelector:selector,mScope:scope,mElement:kAudioObjectPropertyElementMain)
            let block:AudioObjectPropertyListenerBlock={[weak self] _,_ in
                guard let self else{return};self.lock.lock();let notify=self.valid;self.valid=false;self.lock.unlock()
                if notify{onChange(self.id)}
            }
            guard AudioObjectAddPropertyListenerBlock(object,&a,queue,block)==noErr else {
                cancel();throw NSError(domain:"OutputRoute",code:3,userInfo:[NSLocalizedDescriptionKey:"Cannot monitor selected output safely. Preparation refused."])
            }
            listeners.append((object,a,block))
        }
    }
    var isValid:Bool {lock.lock();defer{lock.unlock()};return valid}
    func cancel() {
        lock.lock();valid=false;lock.unlock()
        for (object,var a,block) in listeners {_ = AudioObjectRemovePropertyListenerBlock(object,&a,queue,block)}
        listeners.removeAll()
    }
    deinit{cancel()}
}

struct NativeOutputInspection:Codable {
    let selectedUID:String
    let musicUIDs:[String]
    let musicDeviceTimes:[Double]
    let tickUIDs:[String]
    let anyPlaying:Bool
    let prepared:Bool
    let routeValid:Bool
}
