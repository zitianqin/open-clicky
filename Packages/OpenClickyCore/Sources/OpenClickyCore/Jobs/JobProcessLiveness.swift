import Darwin
import Foundation

// Answers "is this exact process still running?". Injected into `JobStore` so tests
// can say which recorded processes are alive without spawning any.
public protocol JobProcessLivenessChecking: Sendable {
    func isProcessRunning(_ processIdentity: JobProcessIdentity) -> Bool
}

// Reads process start times from the kernel (`sysctl` KERN_PROC_PID). Never sends a
// signal: deciding to end a process is the app's job.
//
// Stage 2 must spawn each job's CLI as the leader of a new process group
// (`posix_spawnattr_setpgroup(0)`), so the commands it runs (Bash children) share the
// group and a leftover can be ended together with them (`killpg(processGroupID)`). The
// recorded `processGroupID` must equal the process id before any group is signalled:
// otherwise the CLI is in OpenClicky's own group.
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
            startTimeMicrosecondsSince1970: Int64(startTime.tv_sec) * microsecondsPerSecond + Int64(startTime.tv_usec),
            processGroupID: processInformation.kp_eproc.e_pgid
        )
    }

    public func isProcessRunning(_ processIdentity: JobProcessIdentity) -> Bool {
        // A different start time means the process id was reused by an unrelated process.
        // The group isn't compared: a process that changed group is still alive and still
        // on the session.
        Self.identityOfRunningProcess(processIdentifier: processIdentity.processIdentifier)?.startTimeMicrosecondsSince1970
            == processIdentity.startTimeMicrosecondsSince1970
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
            guard case .running(let processIdentity) = jobRecord.sessionProcess,
                  processLivenessChecker.isProcessRunning(processIdentity) else {
                return nil
            }
            return JobLeftoverProcess(jobID: jobRecord.id, processIdentity: processIdentity)
        }
    }

    // The record as it should be after launch. A recorded process that is somehow still
    // alive keeps its claim on the session, so the job can't be resumed into a second
    // process until that one is gone. A spawn that was in progress is never just
    // forgotten: the marker is replaced by an interruption that needs the user's
    // confirmation to resume, whatever state the job was in (there is no process to
    // wait for), unless the job failed in a way that can never be resumed.
    static func recoveredRecord(
        _ jobRecord: JobRecord,
        processLivenessChecker: any JobProcessLivenessChecking,
        recoveryDate: Date
    ) -> JobRecord {
        var recoveredJobRecord = jobRecord
        switch jobRecord.sessionProcess {
        case .spawnInProgress:
            recoveredJobRecord.sessionProcess = nil
            recoveredJobRecord.recoverLifecycleStateAfterAppLaunch(agentProcessMayBeUntracked: true, at: recoveryDate)
        case .running(let processIdentity):
            if !processLivenessChecker.isProcessRunning(processIdentity) {
                recoveredJobRecord.sessionProcess = nil
            }
            recoveredJobRecord.recoverLifecycleStateAfterAppLaunch(agentProcessMayBeUntracked: false, at: recoveryDate)
        case nil:
            recoveredJobRecord.recoverLifecycleStateAfterAppLaunch(agentProcessMayBeUntracked: false, at: recoveryDate)
        }
        return recoveredJobRecord
    }
}
