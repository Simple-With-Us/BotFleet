/** Wire contracts only: these types do not enable placement or change admission. */
/** Placement compatibility is independent of health/resources product versions. */
export const PLACEMENT_WIRE_VERSION = "1";
export type HostId = `mac:${string}` | `server:${string}`;
export const HOST_ID_PATTERN = /^(mac|server):[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;
export type Capability = "shell" | "macos" | "desktop";
export type PlacementMode = "localOnly" | "serverFirst" | "macFirst";
export type HostPlatform = "darwin" | "linux";

export interface ControllerEpoch { controllerId: HostId; epoch: number }
export interface PlacementSettings extends ControllerEpoch {
  mode: PlacementMode;
  serverId?: HostId;
  allowOverflowToThisMac: boolean;
  pendingHandoff?: { toControllerId: HostId; epoch: number };
}
export interface Lease extends ControllerEpoch { leaseId: string; jobId: string; host: HostId }

/** Missing values mean Not set; the contract proposes no resource defaults. */
export interface HeadroomSettings {
  reservedCpuCores?: number;
  reservedRamBytes?: number;
  minFreeDiskBytes?: number;
  minFreeInodes?: number;
  minMemoryAvailablePercent?: number;
}
export type EnforcementState =
  | { kind: "kernelCap"; mechanism: string }
  | { kind: "stopWhenOver" }
  | { kind: "gateOnly" }
  | { kind: "priorityOnly" }
  | { kind: "unsupported"; reason: string }
  | { kind: "notApplied"; reason: string; restartRequired: boolean };

/** Null readings are unknown, never zero capacity or zero use. */
export interface CapacitySample {
  /** Wall-clock time the resources were sampled. */
  at: number;
  cores: number | null;
  loadPerCore: number | null;
  ramTotalBytes: number | null;
  ramAvailableBytes: number | null;
  memoryPressure: "normal" | "warning" | "critical" | null;
  memoryAvailablePercent: number | null;
  swapTotalBytes: number | null;
  swapUsedBytes: number | null;
  diskTotalBytes: number | null;
  diskFreeBytes: number | null;
  inodesTotal: number | null;
  inodesFree: number | null;
  dataVolume: { device: string; mountPoint: string } | null;
  rootDiskFreeBytes: number | null;
  /** The bracketed storage-device observation the disk and inode readings above were taken under. */
  storage?: StorageState | null;
}
export type HostResource = "cpu" | "memory" | "swap" | "disk" | "inodes" | "io";
export interface HostProfile {
  id: HostId;
  displayName: string;
  platform: HostPlatform;
  capabilities: Capability[];
  headroomSaved: HeadroomSettings;
  savedAt: number | null;
  headroomApplied: HeadroomSettings;
  appliedAt: number | null;
  enforcement: Record<HostResource, EnforcementState>;
  lastSample: CapacitySample | null;
  lastSeen: number | null;
}
export interface AdmissionVerdict { admit: boolean; reason?: string }
export interface HostResourcesReport {
  hostId: HostId;
  version: string | null;
  platform: HostPlatform;
  capabilities: Capability[];
  sample: CapacitySample;
  storage?: StorageState | null;
  admission: {
    maxSwapPercent: number;
    minFreeDiskBytes: number;
    minFreeInodes?: number;
    /** Headroom (P-BF-6 B7): present only when the owner set the knob. */
    reservedCpuCores?: number;
    reservedRamBytes?: number;
    minMemoryAvailablePercent?: number;
    unknownReading: "admit";
  };
  enforcement: Record<HostResource, EnforcementState>;
  /** Null means unreadable; "max" is an observed unlimited value. */
  observedLimits: Record<string, string | null>;
  limitations: string[];
}
export interface StorageState {
  online: boolean;
  dataDevice: string | null;
  rootDevice: string | null;
  reason?: string;
}
/** Versions are checked before epochs; every state-changing message is fenced. */
export interface PlacementMessage extends ControllerEpoch { version: string }
export interface PlacementIdentity extends PlacementMessage {
  hostId: HostId;
  platform: HostPlatform;
  capabilities: Capability[];
}
export interface RegisterMessage extends PlacementMessage {
  hostId: HostId;
  role: "controller" | "worker";
  capabilities: Capability[];
  sample: CapacitySample;
}
export type RegisterReply = ({ accepted: true; registrationId?: string } | { accepted: false; reason: string }) & ControllerEpoch;
/** Ordering within one controller-issued worker registration. */
export interface WorkerHeartbeatOrder { registrationId: string; sequence: number }
export interface HeartbeatMessage extends PlacementMessage {
  hostId: HostId;
  leases: string[];
  admission: AdmissionVerdict;
  sample: CapacitySample;
  order?: WorkerHeartbeatOrder;
}
export interface HeartbeatReply extends ControllerEpoch { pendingStops: string[] }
export interface ClaimMessage extends PlacementMessage { hostId: HostId; jobId: string }
export type ClaimReply = ({ accepted: true; lease: Lease } | { accepted: false; reason: string }) & ControllerEpoch;
export interface DispatchMessage extends PlacementMessage {
  lease: Lease;
  command: string;
  cwd: string;
  timeoutMs: number;
}
export interface DispatchReply extends ControllerEpoch { accepted: boolean; leaseId: string; reason?: string }
export interface StopMessage extends PlacementMessage { jobId: string; leaseId: string; reason: string }
export interface StopReply extends ControllerEpoch { accepted: boolean; jobId: string; leaseId: string; reason?: string }
export interface PlacementJobOutput {
  text: string;
  /** Only a prefix of the job's combined stdout and stderr was captured. */
  truncated: boolean;
}
export interface ReportMessage extends PlacementMessage {
  jobId: string;
  leaseId: string;
  hostId: HostId;
  status: "completed" | "failed" | "killed" | "lost";
  exitCode: number | null;
  signal: string | null;
  endedAt: number;
  reason?: string;
  output?: PlacementJobOutput;
}
export interface ReportReply extends ControllerEpoch { accepted: boolean; reason?: string }
export interface TakeoverMessage extends PlacementMessage { reconcile: boolean }
export interface TakeoverReply extends ControllerEpoch {
  accepted: boolean;
  reconcile: boolean;
  orphanedJobIds: string[];
  reason?: string;
}
export interface ReleaseMessage extends PlacementMessage { toControllerId: HostId }
export interface ControllerReleaseReply extends ControllerEpoch {
  accepted: boolean;
  releasedFromEpoch?: number;
  reason?: string;
}
export interface EnqueueMessage extends PlacementMessage {
  jobId: string;
  botId: string;
  threadId: string;
  command: string;
  cwd: string;
  timeoutMs: number;
}
export interface EnqueueReply extends ControllerEpoch {
  accepted: boolean;
  jobId: string;
  status: string;
  duplicate?: boolean;
  reason?: string;
  /** Why an accepted job waits, copied from the controller's own record. */
  queuedReason?: string;
}
/** A worker giving back a lease it has not started yet.  Distinct from
 *  `ReleaseMessage`, which hands the controller role itself over. */
export interface LeaseReleaseMessage extends PlacementMessage { hostId: HostId; jobId: string; leaseId: string }
export interface LeaseReleaseReply extends ControllerEpoch { accepted: boolean; jobId: string; reason?: string }
