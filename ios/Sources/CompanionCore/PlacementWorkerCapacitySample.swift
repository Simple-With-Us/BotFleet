import Foundation

/// The worker route requires null keys for unavailable measurements, while
/// other consumers of HostCapacitySample accept omitted measurement keys.
struct WorkerCapacitySample: Encodable {
    var value: HostCapacitySample

    private enum CodingKeys: String, CodingKey {
        case at, cores, loadPerCore, ramTotalBytes, ramAvailableBytes, memoryPressure, memoryAvailablePercent
        case swapTotalBytes, swapUsedBytes, diskTotalBytes, diskFreeBytes, inodesTotal, inodesFree
        case dataVolume, rootDiskFreeBytes, storage
    }

    func encode(to encoder: Encoder) throws {
        var body = encoder.container(keyedBy: CodingKeys.self)
        try body.encode(value.at, forKey: .at)
        try body.encode(value.cores, forKey: .cores)
        try body.encode(value.loadPerCore, forKey: .loadPerCore)
        try body.encode(value.ramTotalBytes, forKey: .ramTotalBytes)
        try body.encode(value.ramAvailableBytes, forKey: .ramAvailableBytes)
        try body.encode(value.memoryPressure, forKey: .memoryPressure)
        try body.encode(value.memoryAvailablePercent, forKey: .memoryAvailablePercent)
        try body.encode(value.swapTotalBytes, forKey: .swapTotalBytes)
        try body.encode(value.swapUsedBytes, forKey: .swapUsedBytes)
        try body.encode(value.diskTotalBytes, forKey: .diskTotalBytes)
        try body.encode(value.diskFreeBytes, forKey: .diskFreeBytes)
        try body.encode(value.inodesTotal, forKey: .inodesTotal)
        try body.encode(value.inodesFree, forKey: .inodesFree)
        try body.encode(value.dataVolume, forKey: .dataVolume)
        try body.encode(value.rootDiskFreeBytes, forKey: .rootDiskFreeBytes)
        try body.encode(value.storage.map { Storage(value: $0) }, forKey: .storage)
    }

    private struct Storage: Encodable {
        var value: HostStorageState

        private enum CodingKeys: String, CodingKey {
            case online, dataDevice, rootDevice, reason
        }

        func encode(to encoder: Encoder) throws {
            var body = encoder.container(keyedBy: CodingKeys.self)
            try body.encode(value.online, forKey: .online)
            try body.encode(value.dataDevice, forKey: .dataDevice)
            try body.encode(value.rootDevice, forKey: .rootDevice)
            try body.encodeIfPresent(value.reason, forKey: .reason)
        }
    }
}
