import Foundation

struct DiagnosticWriterStatus:Equatable {
    var run:String
    var truncated=false
    var incomplete=false
    var droppedRoutineRows=0
    var droppedTerminalRows=0
    var message=""
}
struct DiagnosticWriterAdmission {let queued:Bool;let status:DiagnosticWriterStatus}

/// The production sink is used only by one private serial queue. Tests inject a
/// bounded fake sink; neither path has audio or UI access.
protocol DiagnosticSink:AnyObject {
    func rotate(run:String)throws
    func write(_ data:Data,expectedSize:Int)throws
}
final class DiagnosticFileSink:DiagnosticSink {
    let directory:URL
    private var file:URL{directory.appendingPathComponent("transport.jsonl")}
    init(directory:URL){self.directory=directory} // No filesystem call on caller.
    func rotate(run:String)throws {
        let fm=FileManager.default
        try fm.createDirectory(at:directory,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        if fm.fileExists(atPath:file.path) {
            let archived=directory.appendingPathComponent("run-\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString).jsonl")
            try fm.copyItem(at:file,to:archived)
        }
        try Data().write(to:file,options:.atomic)
        try fm.setAttributes([.posixPermissions:0o600],ofItemAtPath:file.path)
    }
    func write(_ data:Data,expectedSize:Int)throws {
        let handle=try FileHandle(forWritingTo:file)
        do {
            let offset=try handle.seekToEnd()
            guard offset==UInt64(expectedSize) else{throw NSError(domain:"DiagnosticFileChanged",code:1)}
            try handle.write(contentsOf:data)
            try handle.close()
        }catch{try? handle.close();throw error}
    }
}

/// Immutable pre-serialized rows cross this boundary. Admission locks never do IO.
/// At most64 routine rows,42 terminal rows and one truncation marker may wait.
/// Terminal quotas and byte reserve are per run and never renewed by saturation.
final class AsyncDiagnosticWriter {
    static let maximumPendingRoutine=64
    static let maximumRoutineRowBytes=16*1024
    private let queue=DispatchQueue(label:"flashlights.realign.diagnostics",qos:.utility)
    private let lock=NSLock()
    private let sink:DiagnosticSink
    private let onStatus:(DiagnosticWriterStatus)->Void
    private var activeRun:String?
    private var rotating=false
    private var pendingRoutine=0
    private var pendingTerminal=0
    private var terminalAdmissions:[String:Int]=[:]
    private var disabledRoutine=false
    private var noticeQueued=false
    private var status=DiagnosticWriterStatus(run:"")
    // Accessed only on the serial queue after successful rotation.
    private var budget=DiagnosticsBudget()
    private var bytes=0
    private var noticeWritten=false
    init(directory:URL,onStatus:@escaping(DiagnosticWriterStatus)->Void){sink=DiagnosticFileSink(directory:directory);self.onStatus=onStatus}
    init(sink:DiagnosticSink,onStatus:@escaping(DiagnosticWriterStatus)->Void){self.sink=sink;self.onStatus=onStatus}
    func currentStatus()->DiagnosticWriterStatus{lock.lock();defer{lock.unlock()};return status}
    func pendingCounts()->(routine:Int,terminal:Int,rotation:Bool){lock.lock();defer{lock.unlock()};return(pendingRoutine,pendingTerminal,rotating)}
    /// Caller must be stopped. Opening/arming waits for this asynchronous result.
    /// One pending rotation only; previous accepted rows are ordered before it.
    @discardableResult func beginRun(_ run:String,stopped:Bool,completion:@escaping(Result<DiagnosticWriterStatus,Error>)->Void)->Bool {
        lock.lock()
        guard stopped,!run.isEmpty,!rotating,activeRun != run else{lock.unlock();return false}
        rotating=true
        queue.async {[self] in
            do {
                try sink.rotate(run:run)
                budget=DiagnosticsBudget();bytes=0;noticeWritten=false
                lock.lock();activeRun=run;rotating=false;pendingRoutine=0;pendingTerminal=0
                terminalAdmissions=[:];disabledRoutine=false;noticeQueued=false
                status=DiagnosticWriterStatus(run:run);let ready=status;lock.unlock()
                completion(.success(ready))
            }catch {
                lock.lock();rotating=false;activeRun=nil;status=DiagnosticWriterStatus(run:run,incomplete:true,message:"Diagnostic rotation failed: \(error.localizedDescription)");let failed=status;lock.unlock()
                onStatus(failed);completion(.failure(error))
            }
        }
        lock.unlock();return true
    }
    /// Returns queue admission only, not disk-write success. Rejections are visible
    /// immediately in the returned status; no task is queued for every dropped row.
    func append(run:String,event:String,data:Data)->DiagnosticWriterAdmission {
        lock.lock()
        guard activeRun==run,!rotating else {
            let stale=DiagnosticWriterStatus(run:run,incomplete:true,message:"Row rejected outside its active diagnostic run")
            lock.unlock();return .init(queued:false,status:stale)
        }
        let terminal=DiagnosticsBudget.terminalLimits[event] != nil
        if terminal {
            guard terminalAdmissions[event,default:0]<(DiagnosticsBudget.terminalLimits[event] ?? 0) else{let result=status;lock.unlock();return .init(queued:false,status:result)}
            terminalAdmissions[event,default:0] += 1
            guard !data.isEmpty,data.count<=(DiagnosticsBudget.terminalMaximumBytes[event] ?? 0) else {
                status.incomplete=true;status.droppedTerminalRows += 1;status.message="Oversized required terminal diagnostic rejected"
                let result=status;lock.unlock();return .init(queued:false,status:result)
            }
            pendingTerminal += 1
        }else{
            guard !data.isEmpty,data.count<=Self.maximumRoutineRowBytes,!disabledRoutine,pendingRoutine<Self.maximumPendingRoutine else {
                status.truncated=true;status.droppedRoutineRows += 1;disabledRoutine=true
                status.message="Routine diagnostic queue/row limit reached; terminal capacity remains reserved"
                if !noticeQueued {
                    noticeQueued=true;let at=ProcessInfo.processInfo.systemUptime
                    queue.async {[self] in emitNotice(run:run,time:at,reason:"Routine pending queue or row-size limit")}
                }
                let result=status;lock.unlock();return .init(queued:false,status:result)
            }
            pendingRoutine += 1
        }
        queue.async {[self] in
            writeRow(run:run,event:event,data:data)
            lock.lock();if terminal{pendingTerminal -= 1}else{pendingRoutine -= 1};lock.unlock()
        }
        let result=status;lock.unlock();return .init(queued:true,status:result)
    }
    private func publishFailure(run:String,terminal:Bool,message:String) {
        lock.lock();let first = !status.incomplete
        status.incomplete=true;disabledRoutine=true
        if terminal{status.droppedTerminalRows += 1}else{status.droppedRoutineRows += 1}
        status.message=message;let current=status;lock.unlock()
        if first{onStatus(current)}
    }
    private func writeRow(run:String,event:String,data:Data) {
        // Rotation is queued after every previously admitted row, so activeRun
        // cannot change while this serial work executes. No disk read on caller.
        switch budget.admit(event:event,bytes:data.count,currentSize:bytes) {
        case .write:
            do {try sink.write(data,expectedSize:bytes);bytes += data.count}
            catch{budget.recordWriteFailure();publishFailure(run:run,terminal:DiagnosticsBudget.terminalLimits[event] != nil,message:"Diagnostic write failed: \(error.localizedDescription)")}
        case .drop:
            lock.lock();status.truncated=budget.truncated || status.truncated;status.incomplete=budget.incomplete || status.incomplete
            if DiagnosticsBudget.terminalLimits[event] != nil{status.droppedTerminalRows += 1}else{status.droppedRoutineRows += 1;disabledRoutine=true}
            let current=status;lock.unlock();onStatus(current)
        case .writeTruncationNotice:
            lock.lock();status.truncated=true;status.droppedRoutineRows += 1;disabledRoutine=true;noticeQueued=true;let current=status;lock.unlock()
            emitNotice(run:run,time:ProcessInfo.processInfo.systemUptime,reason:"Routine byte budget exhausted");onStatus(current)
        }
    }
    private func emitNotice(run:String,time:Double,reason:String) {
        guard !noticeWritten else{return};noticeWritten=true
        let row:[String:Any] = ["event":"LOG_TRUNCATED","runTag":run,"monotonic":time,"reason":reason,"totalByteCap":DiagnosticsBudget.totalBytes,"terminalBytesReserved":DiagnosticsBudget.terminalReserve]
        do {
            var data=try JSONSerialization.data(withJSONObject:row,options:.sortedKeys);data.append(10)
            guard data.count<=DiagnosticsBudget.noticeMaximumBytes,bytes+data.count<=DiagnosticsBudget.totalBytes else{throw NSError(domain:"DiagnosticNoticeBudget",code:1)}
            try sink.write(data,expectedSize:bytes);bytes += data.count
        }catch{budget.recordWriteFailure();publishFailure(run:run,terminal:false,message:"Diagnostic truncation marker could not be written")}
    }
}
