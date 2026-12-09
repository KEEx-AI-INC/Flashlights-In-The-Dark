import Foundation

/// Explicit operator intent, never inferred from timing or written into audio by staging.
struct MeasureLocator {
    struct Target:Equatable {
        let measure:Int
        let quarter:Double
        let source:Double
    }
    struct Stage:Equatable {
        let target:Target
        let runGeneration:UInt64
        let renderGeneration:UInt64
    }
    let targets:[Int:Target]
    private(set) var text=""
    private(set) var staged:Stage?
    private(set) var status="Enter a score measure, then Return. Next genuine Space commits only while music is playing."
    init?(rows:[QuarterDisplay]) {
        guard MeasureGrid(rows:rows) != nil else{return nil}
        var targets:[Int:Target]=[:]
        for row in rows where row.quarterInMeasure==1 {
            guard row.measure>0,targets[row.measure]==nil,row.quarter>=0,row.quarter<535,
                  row.sourceSeconds.isFinite,abs(row.sourceSeconds-FullScoreMap.sourceSeconds(atQuarter:row.quarter))<0.000001 else{return nil}
            targets[row.measure] = .init(measure:row.measure,quarter:row.quarter,source:FullScoreMap.sourceSeconds(atQuarter:row.quarter))
        }
        guard !targets.isEmpty else{return nil};self.targets=targets
    }
    mutating func edit(_ value:String) {
        text=value;staged=nil
        status="Not staged. Return validates this measure; music is unchanged."
    }
    mutating func clear(_ reason:String="Locator cleared") {staged=nil;status=reason}
    mutating func stage(runGeneration:UInt64,renderGeneration:UInt64,live:Bool)->Bool {
        staged=nil
        guard live else{status="Locator unavailable until live music begins. Normal opening is unchanged until an explicit live override.";return false}
        let bytes=Array(text.utf8)
        guard !bytes.isEmpty,bytes.count<=3,bytes.allSatisfy({(48...57).contains($0)}),let number=Int(text),let target=targets[number] else{
            status="Use an actual score measure, 1–\(targets.keys.max() ?? 0), using digits only. Nothing is staged.";return false
        }
        staged = .init(target:target,runGeneration:runGeneration,renderGeneration:renderGeneration)
        status="STAGED: measure \(number), quarter 1. NEXT SPACE RELOCATES. Music is still unchanged."
        return true
    }
    /// Only the registered physical-event path may consume this one-shot intent.
    mutating func consume(runGeneration:UInt64,renderGeneration:UInt64)->Target? {
        guard let current=staged else{return nil};staged=nil
        guard current.runGeneration==runGeneration,current.renderGeneration==renderGeneration else{status="Expired staged locator discarded";return nil}
        status="Committing measure \(current.target.measure) on this actual Space"
        return current.target
    }
}

struct LocatorRequest:Equatable {
    let target:MeasureLocator.Target
    let eventTime:Double
    let eventID:Int
    let receivedAt:Double
    let rate:Double
    let offset:Double
    let oldRenderGeneration:UInt64
    let runGeneration:UInt64
}
