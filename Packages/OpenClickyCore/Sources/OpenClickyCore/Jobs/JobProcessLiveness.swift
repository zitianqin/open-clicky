import Darwin
import Foundation

// Answers "is this exact process still running?". Injected into `JobStore` so tests
// can say which recorded processes are alive without spawning any.
public protocol JobProcessLivenessChecking: Sendable {
    func isProcessRunning(_ processIdentity: JobProcessIdentity) -> Bool
}

// Reads process start times from the kernel (`sysctl` KERN_PROC_PID). Never sends a
// signal: deciding to end a process is the app's job.
public struct SystemJobProcessLivenessChecker: JobProcessLivenessChecking {
    public init() {}

    // The identity to store right after spawning a job's process. Nil if no such
    // process exists (it already exited) or has already been reaped down to a zombie.
    public static func identityOfRunningProcess(processIdentifier: Int32) -> JobProcessIdentity? {
        var managementInformationBaseName: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, processIdentifier]
        var processInformation = kinfo_proc()
        var processInformationByteCount = MemoryLayout<kinfo_proc>.stride
        let sysctlResult = sysctl(
            &managementInformationBaseName,
            UInt32(managementInformationBaseName.count),
            &processInformation,
            &processInformationByteCount,
            nil,
            0
        )
        // A missing process isn't an error for sysctl: it returns success with no data.
        guard sysctlResult == 0, processInformationByteCount > 0 else {
            return nil
        }
        // A zombie has exited and only waits for its parent; it can't be doing work.
        guard processInformation.kp_proc.p_stat != SZOMB else {
            return nil
        }
        let startTime = processInformation.kp_proc.p_starttime
        let microsecondsPerSecond: Int64 = 1_000_000
        return JobProcessIdentity(
            processIdentifier: processIdentifier,
            startTimeMicrosecondsSince1970: Int64(startTime.tv_sec) * microsecondsPerSecond + Int64(startTime.tv_usec)
        )
    }

    public func isProcessRunning(_ processIdentity: JobProcessIdentity) -> Bool {
        // A different start time means the process id was reused by an unrelated process.
        Self.identityOfRunningProcess(processIdentifier: processIdentity.processIdentifier) == processIdentity
    }
}

// A job's CLI process that outlived the OpenClicky that started it.
public struct JobLeftoverProcess: Hashable, Sendable {
    public let jobID: JobID
    public let processIdentity: JobProcessIdentity
}

// Pure decisions for what to do with job records when OpenClicky launches. The app:
// 1. asks for `leftoverProcesses` and ends each one (a crash can leave a CLI working
//    on a job nobody is watching, and a second process on the same session would lose
//    turns, as measured in stage 0);
// 2. then marks the jobs interrupted (`JobStore.finishLaunchRecovery`).
enum JobLaunchRecovery {
    static func leftoverProcesses(
        in jobRecords: [JobRecord],
        processLivenessChecker: any JobProcessLivenessChecking
    ) -> [JobLeftoverProcess] {
        jobRecords.compactMap { jobRecord in
            guard let runningProcess = jobRecord.runningProcess,
                  processLivenessChecker.isProcessRunning(runningProcess) else {
                return nil
            }
            return JobLeftoverProcess(jobID: jobRecord.id, processIdentity: runningProcess)
        }
    }

    // The record as it should be after launch. A process that is somehow still alive
    // keeps its claim on the session, so the job can't be resumed into a second process
    // until that one is gone.
    static func recoveredRecord(
        _ jobRecord: JobRecord,
        processLivenessChecker: any JobProcessLivenessChecking,
        recoveryDate: Date
    ) -> JobRecord {
        var recoveredJobRecord = jobRecord
        recoveredJobRecord.recoverLifecycleStateAfterAppLaunch(at: recoveryDate)
        if let runningProcess = jobRecord.runningProcess, !processLivenessChecker.isProcessRunning(runningProcess) {
            recoveredJobRecord.runningProcess = nil
        }
        return recoveredJobRecord
    }
}
