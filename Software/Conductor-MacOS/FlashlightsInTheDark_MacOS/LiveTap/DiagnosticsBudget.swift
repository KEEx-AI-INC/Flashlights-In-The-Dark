import Foundation

/// Bounded per-run diagnostic admission. Audio does not depend on diagnostic IO.
/// Reserve cannot be consumed by routine traffic, even at the debounce limit.
struct DiagnosticsBudget {
    static let totalBytes=8*1024*1024
    static let terminalReserve=256*1024
    static let routineBytes=totalBytes-terminalReserve
    static let noticeMaximumBytes=4096
    enum Admission {case write,writeTruncationNotice,drop}
    private(set) var truncated=false
    private(set) var droppedRoutineRows=0
    private(set) var terminalWriteFailures=0
    private(set) var writeFailures=0
    var incomplete:Bool{terminalWriteFailures>0 || writeFailures>0}
    mutating func recordWriteFailure(){writeFailures += 1}
    private var terminalCounts:[String:Int]=[:]
    static let terminalMaximumBytes=["STOP_LATCHED":8192,"LOCAL_TAIL_FROZEN":8192,"STOPPED_RENDER_OBSERVATION":4096]
    static let terminalLimits=["STOP_LATCHED":1,"LOCAL_TAIL_FROZEN":1,"STOPPED_RENDER_OBSERVATION":40]
    mutating func admit(event:String,bytes:Int,currentSize:Int)->Admission {
        guard bytes>0,currentSize>=0,currentSize<=Self.totalBytes,bytes<=Self.totalBytes else {
            if Self.terminalLimits[event] != nil{terminalWriteFailures += 1}else{droppedRoutineRows += 1}
            truncated=true;return .drop
        }
        if let limit=Self.terminalLimits[event] {
            guard terminalCounts[event,default:0]<limit else{return .drop}
            guard bytes<=(Self.terminalMaximumBytes[event] ?? 0),bytes<=Self.totalBytes-currentSize else {
                terminalWriteFailures += 1;return .drop
            }
            terminalCounts[event,default:0] += 1;return .write
        }
        if !truncated,currentSize<=Self.routineBytes,bytes<=Self.routineBytes-currentSize{return .write}
        droppedRoutineRows += 1
        if !truncated {
            truncated=true
            if Self.noticeMaximumBytes<=Self.totalBytes-currentSize{return .writeTruncationNotice}
        }
        return .drop
    }
}
