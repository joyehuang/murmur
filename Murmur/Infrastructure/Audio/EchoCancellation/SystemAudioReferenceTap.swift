import AudioToolbox
import Atomics
import CoreAudio
import Foundation
import os

/// Captures what this Mac is playing through a Core Audio process tap (macOS 14.2+), as the
/// reference signal for speaker echo cancellation.
///
/// The tap is read-only: playback is never paused, muted, ducked or re-routed, unlike VoiceProcessingIO.
/// It needs the "System Audio Recording" permission (NSAudioCaptureUsageDescription); without it the
/// tap delivers silence and echo cancellation simply has nothing to remove.
final class SystemAudioReferenceTap: @unchecked Sendable {
    /// One callback's worth of reference audio, downmixed to mono at `sampleRate`.
    final class Chunk: @unchecked Sendable {
        let samples: UnsafeMutablePointer<Float32>
        let capacity: Int
        var frameCount = 0
        var hostTime: UInt64 = 0
        var sampleRate: Double = 0
        var gain: Float = 1

        init(capacity: Int) {
            self.capacity = capacity
            samples = UnsafeMutablePointer<Float32>.allocate(capacity: capacity)
        }

        deinit { samples.deallocate() }
    }

    struct Route: Equatable {
        let deviceID: AudioDeviceID
        let uid: String
        let name: String
        /// False for headphones and Bluetooth outputs: nothing they play reaches the microphone.
        let canEcho: Bool
    }

    /// Prefix of the private aggregate device's UID; device pickers must not list it as a microphone.
    static let deviceUIDPrefix = "app.murmur.echo-reference"

    static func isEchoReferenceDevice(uid: String) -> Bool {
        uid.hasPrefix(deviceUIDPrefix)
    }

    private let logger = Logger(subsystem: "app.murmur", category: "EchoReferenceTap")
    private let queue = DispatchQueue(label: "app.murmur.echoReferenceTap", qos: .userInitiated)

    // Lock-free single-producer (IO thread) / single-consumer (recorder processing queue) ring.
    private let chunks: [Chunk]
    private let writeIndex = ManagedAtomic<UInt64>(0)
    private let readIndex = ManagedAtomic<UInt64>(0)
    private let droppedChunks = ManagedAtomic<UInt64>(0)
    private let outputGainBits = ManagedAtomic<UInt32>(Float32(1).bitPattern)
    private let deliveredSignal = ManagedAtomic(false)

    // Owned by `queue`.
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private var tapRoute: Route?
    private var tapChannelCount: UInt32 = 2
    private var tapSampleRate: Double = 48000
    private var isRunning = false
    /// IO is running only for the one-time permission request, not for a recording.
    private var isProbingPermission = false
    private var listenedOutputDevice = AudioDeviceID(0)
    private var systemListenerInstalled = false
    private var deviceListenerBlock: AudioObjectPropertyListenerBlock?
    private var systemListenerBlock: AudioObjectPropertyListenerBlock?

    private let routeLock = NSLock()
    private var cachedRoute: Route?

    init(chunkCapacity: Int = 8192, chunkCount: Int = 160) {
        chunks = (0..<chunkCount).map { _ in Chunk(capacity: chunkCapacity) }
    }

    deinit {
        // No other references remain (listeners hold it weakly), so tear down directly.
        destroyTap()
        removeListeners()
    }

    // MARK: - Route

    /// The current default output route (cheap HAL reads; safe off the main thread).
    static func currentRoute() -> Route? {
        let deviceID: AudioDeviceID = systemProperty(kAudioHardwarePropertyDefaultOutputDevice, AudioDeviceID(0))
        guard deviceID != 0, let uid = stringProperty(deviceID, kAudioDevicePropertyDeviceUID) else { return nil }
        let name = stringProperty(deviceID, kAudioObjectPropertyName) ?? uid
        let transport: UInt32 = deviceProperty(deviceID, kAudioDevicePropertyTransportType, UInt32(0))

        var canEcho = true
        switch transport {
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE:
            canEcho = false  // AirPods / headsets (and their latency is beyond the echo filter anyway)
        case kAudioDeviceTransportTypeBuiltIn:
            // Built-in output reports its data source: 'ispk' internal speakers, 'hdpn' headphone jack.
            let source: UInt32 = deviceProperty(
                deviceID, kAudioDevicePropertyDataSource, UInt32(0), scope: kAudioDevicePropertyScopeOutput)
            canEcho = source != 0x6864_706E  // 'hdpn'
        default:
            let lowered = name.lowercased()
            canEcho = !["headphone", "headset", "airpods", "earbuds", "earphone"].contains { lowered.contains($0) }
        }
        if isEchoReferenceDevice(uid: uid) { canEcho = false }
        return Route(deviceID: deviceID, uid: uid, name: name, canEcho: canEcho)
    }

    /// Route of the running (or last prepared) tap; read from any thread.
    var route: Route? {
        routeLock.lock()
        defer { routeLock.unlock() }
        return cachedRoute
    }

    /// Linear playback gain of the output device (volume and mute), applied to the pre-volume tap.
    var outputGain: Float {
        Float32(bitPattern: outputGainBits.load(ordering: .relaxed))
    }

    /// True once the tap has delivered any non-silent audio since the last `start()`.
    var hasDeliveredSignal: Bool {
        deliveredSignal.load(ordering: .relaxed)
    }

    // MARK: - Lifecycle (all asynchronous on the tap queue; never blocks the hotkey path)

    private static let permissionRequestedDefaultsKey = "echoReferencePermissionRequested"

    /// Builds the tap and its private aggregate device ahead of the first recording.
    func prepare() {
        queue.async { [self] in
            guard ensureTap() else { return }
            requestPermissionOnce()
        }
    }

    /// macOS asks for "System Audio Recording" the first time a tap actually runs. Run it briefly once
    /// while idle (normally right after launch) so the prompt never interrupts a dictation.
    private func requestPermissionOnce() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: Self.permissionRequestedDefaultsKey), !isRunning, let ioProcID else { return }
        // Blocks this queue until the user answers the prompt; marked done only afterwards, so a quit
        // with the prompt still open asks again at the next launch rather than during a dictation.
        let status = AudioDeviceStart(aggregateID, ioProcID)
        defaults.set(true, forKey: Self.permissionRequestedDefaultsKey)
        guard status == noErr else { return }
        isRunning = true
        isProbingPermission = true
        logger.notice("🔊 Echo reference tap requested the System Audio Recording permission")
        queue.asyncAfter(deadline: .now() + 0.3) { [self] in
            guard isProbingPermission else { return }  // a recording took the running tap over
            isProbingPermission = false
            stopIO()
        }
    }

    func start() {
        queue.async { [self] in
            if isProbingPermission {
                isProbingPermission = false  // keep the already running IO for this recording
                deliveredSignal.store(false, ordering: .relaxed)
                refreshOutputGain()
                return
            }
            guard !isRunning, ensureTap(), let ioProcID else { return }
            deliveredSignal.store(false, ordering: .relaxed)
            refreshOutputGain()
            let startedAt = CFAbsoluteTimeGetCurrent()
            let status = AudioDeviceStart(aggregateID, ioProcID)
            if status == noErr {
                isRunning = true
                let elapsedMs = (CFAbsoluteTimeGetCurrent() - startedAt) * 1000
                logger.notice(
                    "🔊 Echo reference tap started output=\(self.tapRoute?.name ?? "?", privacy: .public) gain=\(self.outputGain, format: .fixed(precision: 3), privacy: .public) startMs=\(elapsedMs, format: .fixed(precision: 1), privacy: .public)"
                )
            } else {
                logger.warning("🔊 Echo reference tap failed to start: \(status, privacy: .public)")
                destroyTap()
            }
        }
    }

    func stop() {
        queue.async { [self] in
            isProbingPermission = false
            stopIO()
        }
    }

    /// Asynchronous: the queue can be blocked for as long as the permission prompt is on screen.
    func teardown() {
        queue.async { [self] in destroyTap() }
    }

    // MARK: - Consumer side (recorder processing queue)

    /// Drops everything queued so far (stale audio from before this recording).
    func discardQueuedChunks() {
        readIndex.store(writeIndex.load(ordering: .acquiring), ordering: .releasing)
    }

    /// Hands queued chunks to `body` in order. Single consumer only.
    func drain(_ body: (Chunk) -> Void) {
        while true {
            let read = readIndex.load(ordering: .relaxed)
            guard read < writeIndex.load(ordering: .acquiring) else { break }
            body(chunks[Int(read % UInt64(chunks.count))])
            readIndex.store(read + 1, ordering: .releasing)
        }
        let dropped = droppedChunks.exchange(0, ordering: .relaxed)
        if dropped > 0 {
            logger.warning("🔊 Echo reference dropped \(dropped, privacy: .public) chunks (consumer behind)")
        }
    }

    // MARK: - Tap construction

    /// Creates (or re-creates after an output change) the tap. Returns false when the route needs none.
    private func ensureTap() -> Bool {
        installSystemListener()
        let route = Self.currentRoute()
        routeLock.lock()
        cachedRoute = route
        routeLock.unlock()

        guard let route, route.canEcho else {
            if !isRunning { destroyTap() }
            return false
        }
        if aggregateID != kAudioObjectUnknown, tapRoute == route { return true }
        if isRunning { return aggregateID != kAudioObjectUnknown }  // keep the running tap until stop
        destroyTap()

        let startedAt = CFAbsoluteTimeGetCurrent()
        // All processes, this app included (its own start sound is echo too); stereo mixdown.
        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        description.name = "Murmur Echo Reference"
        description.uuid = UUID()
        description.isPrivate = true
        description.muteBehavior = .unmuted

        var newTapID = AudioObjectID(kAudioObjectUnknown)
        var status = AudioHardwareCreateProcessTap(description, &newTapID)
        guard status == noErr, newTapID != kAudioObjectUnknown else {
            logger.warning("🔊 Echo reference tap unavailable: AudioHardwareCreateProcessTap=\(status, privacy: .public)")
            return false
        }
        tapID = newTapID

        let format: AudioStreamBasicDescription = Self.deviceProperty(
            newTapID, kAudioTapPropertyFormat, AudioStreamBasicDescription())
        guard format.mFormatID == kAudioFormatLinearPCM,
            format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
            format.mBitsPerChannel == 32, format.mSampleRate > 0
        else {
            logger.warning("🔊 Echo reference tap has an unsupported format; echo cancellation off")
            destroyTap()
            return false
        }
        tapSampleRate = format.mSampleRate
        tapChannelCount = max(1, format.mChannelsPerFrame)

        let aggregateDescription: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Murmur Echo Reference",
            kAudioAggregateDeviceUIDKey: "\(Self.deviceUIDPrefix).\(UUID().uuidString)",
            kAudioAggregateDeviceMainSubDeviceKey: route.uid,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: route.uid]],
            kAudioAggregateDeviceTapListKey: [
                [kAudioSubTapDriftCompensationKey: true, kAudioSubTapUIDKey: description.uuid.uuidString]
            ],
        ]
        var newAggregateID = AudioObjectID(kAudioObjectUnknown)
        status = AudioHardwareCreateAggregateDevice(aggregateDescription as CFDictionary, &newAggregateID)
        guard status == noErr, newAggregateID != kAudioObjectUnknown else {
            logger.warning("🔊 Echo reference aggregate device failed: \(status, privacy: .public)")
            destroyTap()
            return false
        }
        aggregateID = newAggregateID

        var procID: AudioDeviceIOProcID?
        status = AudioDeviceCreateIOProcID(
            newAggregateID, Self.ioProc, Unmanaged.passUnretained(self).toOpaque(), &procID)
        guard status == noErr, let procID else {
            logger.warning("🔊 Echo reference IOProc failed: \(status, privacy: .public)")
            destroyTap()
            return false
        }
        ioProcID = procID
        tapRoute = route
        listenToOutputDevice(route.deviceID)
        refreshOutputGain()

        let elapsedMs = (CFAbsoluteTimeGetCurrent() - startedAt) * 1000
        logger.notice(
            "🔊 Echo reference tap ready output=\(route.name, privacy: .public) rate=\(self.tapSampleRate, privacy: .public) channels=\(self.tapChannelCount, privacy: .public) buildMs=\(elapsedMs, format: .fixed(precision: 1), privacy: .public)"
        )
        return true
    }

    private func stopIO() {
        guard isRunning, aggregateID != kAudioObjectUnknown, let ioProcID else { return }
        AudioDeviceStop(aggregateID, ioProcID)
        isRunning = false
    }

    private func destroyTap() {
        isProbingPermission = false
        stopIO()
        if aggregateID != kAudioObjectUnknown {
            if let ioProcID { AudioDeviceDestroyIOProcID(aggregateID, ioProcID) }
            AudioHardwareDestroyAggregateDevice(aggregateID)
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
        }
        ioProcID = nil
        aggregateID = AudioObjectID(kAudioObjectUnknown)
        tapID = AudioObjectID(kAudioObjectUnknown)
        tapRoute = nil
    }

    // MARK: - IO thread

    private static let ioProc: AudioDeviceIOProc = { _, _, inputData, inputTime, _, _, clientData in
        guard let clientData else { return noErr }
        let tap = Unmanaged<SystemAudioReferenceTap>.fromOpaque(clientData).takeUnretainedValue()
        tap.capture(inputData, inputTime)
        return noErr
    }

    private func capture(_ inputData: UnsafePointer<AudioBufferList>, _ inputTime: UnsafePointer<AudioTimeStamp>) {
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inputData))
        guard let first = buffers.first, first.mData != nil, first.mDataByteSize > 0 else { return }

        let write = writeIndex.load(ordering: .relaxed)
        guard write - readIndex.load(ordering: .acquiring) < UInt64(chunks.count) else {
            droppedChunks.wrappingIncrement(ordering: .relaxed)
            return
        }
        let chunk = chunks[Int(write % UInt64(chunks.count))]

        var frames = 0
        var heard = false
        if buffers.count == 1 {
            // Interleaved: downmix every frame's channels.
            let channels = Int(max(1, first.mNumberChannels))
            let samples = first.mData!.assumingMemoryBound(to: Float32.self)
            frames = min(Int(first.mDataByteSize) / (4 * channels), chunk.capacity)
            let scale = 1 / Float32(channels)
            for i in 0..<frames {
                var sum: Float32 = 0
                for c in 0..<channels { sum += samples[i * channels + c] }
                let value = sum * scale
                chunk.samples[i] = value
                if value != 0 { heard = true }
            }
        } else {
            // Non-interleaved: one buffer per channel.
            frames = min(Int(first.mDataByteSize) / 4, chunk.capacity)
            let scale = 1 / Float32(buffers.count)
            for i in 0..<frames { chunk.samples[i] = 0 }
            for buffer in buffers {
                guard let data = buffer.mData else { continue }
                let samples = data.assumingMemoryBound(to: Float32.self)
                let count = min(frames, Int(buffer.mDataByteSize) / 4)
                for i in 0..<count { chunk.samples[i] += samples[i] * scale }
            }
            for i in 0..<frames where chunk.samples[i] != 0 {
                heard = true
                break
            }
        }
        guard frames > 0 else { return }

        chunk.frameCount = frames
        chunk.hostTime = inputTime.pointee.mFlags.contains(.hostTimeValid) ? inputTime.pointee.mHostTime : 0
        chunk.sampleRate = tapSampleRate
        chunk.gain = Float32(bitPattern: outputGainBits.load(ordering: .relaxed))
        if heard { deliveredSignal.store(true, ordering: .relaxed) }
        writeIndex.store(write + 1, ordering: .releasing)
    }

    // MARK: - Output volume / route listeners

    private func refreshOutputGain() {
        guard let deviceID = tapRoute?.deviceID else { return }
        outputGainBits.store(Self.playbackGain(deviceID: deviceID).bitPattern, ordering: .relaxed)
    }

    /// The tap sees audio before the device volume; scale the reference by what is actually played.
    static func playbackGain(deviceID: AudioDeviceID) -> Float32 {
        let scope = kAudioDevicePropertyScopeOutput
        for element in [kAudioObjectPropertyElementMain, 1] as [AudioObjectPropertyElement] {
            var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyMute, mScope: scope, mElement: element)
            if AudioObjectHasProperty(deviceID, &address) {
                let muted: UInt32 = deviceProperty(deviceID, kAudioDevicePropertyMute, UInt32(0), scope: scope, element: element)
                if muted != 0 { return 0 }
                break
            }
        }
        var decibels: [Float32] = []
        for element in [kAudioObjectPropertyElementMain, 1, 2] as [AudioObjectPropertyElement] {
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyVolumeDecibels, mScope: scope, mElement: element)
            guard AudioObjectHasProperty(deviceID, &address) else { continue }
            decibels.append(deviceProperty(deviceID, kAudioDevicePropertyVolumeDecibels, Float32(0), scope: scope, element: element))
            if element == kAudioObjectPropertyElementMain { break }
        }
        guard !decibels.isEmpty else { return 1 }  // no software volume (digital outputs): full scale
        let averageDecibels = decibels.reduce(0, +) / Float32(decibels.count)
        return averageDecibels <= -96 ? 0 : powf(10, averageDecibels / 20)
    }

    private func installSystemListener() {
        guard !systemListenerInstalled else { return }
        systemListenerInstalled = true
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            // A new default output: rebuild lazily (before the next recording), never mid-recording.
            guard let self else { return }
            if !self.isRunning, self.aggregateID != kAudioObjectUnknown {
                self.destroyTap()
                _ = self.ensureTap()
            }
        }
        systemListenerBlock = block
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, block)
    }

    private func listenToOutputDevice(_ deviceID: AudioDeviceID) {
        guard listenedOutputDevice != deviceID else { return }
        removeDeviceListeners()
        let block: AudioObjectPropertyListenerBlock = { [weak self] count, addresses in
            guard let self else { return }
            let selectors = (0..<Int(count)).map { addresses[$0].mSelector }
            if selectors.contains(kAudioDevicePropertyDataSource) {
                // Headphones plugged in or out of the built-in jack.
                if !self.isRunning {
                    self.destroyTap()
                    _ = self.ensureTap()
                }
            } else {
                self.refreshOutputGain()
            }
        }
        deviceListenerBlock = block
        listenedOutputDevice = deviceID
        for selector in Self.outputDeviceSelectors {
            var address = AudioObjectPropertyAddress(
                mSelector: selector, mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
            if AudioObjectHasProperty(deviceID, &address) {
                AudioObjectAddPropertyListenerBlock(deviceID, &address, queue, block)
            }
            if selector == kAudioDevicePropertyVolumeScalar {
                for channel: AudioObjectPropertyElement in [1, 2] {
                    var channelAddress = AudioObjectPropertyAddress(
                        mSelector: selector, mScope: kAudioDevicePropertyScopeOutput, mElement: channel)
                    if AudioObjectHasProperty(deviceID, &channelAddress) {
                        AudioObjectAddPropertyListenerBlock(deviceID, &channelAddress, queue, block)
                    }
                }
            }
        }
    }

    private static let outputDeviceSelectors: [AudioObjectPropertySelector] = [
        kAudioDevicePropertyVolumeScalar, kAudioDevicePropertyMute, kAudioDevicePropertyDataSource,
    ]

    private func removeDeviceListeners() {
        guard listenedOutputDevice != 0, let block = deviceListenerBlock else { return }
        for selector in Self.outputDeviceSelectors {
            for element: AudioObjectPropertyElement in [kAudioObjectPropertyElementMain, 1, 2] {
                var address = AudioObjectPropertyAddress(
                    mSelector: selector, mScope: kAudioDevicePropertyScopeOutput, mElement: element)
                AudioObjectRemovePropertyListenerBlock(listenedOutputDevice, &address, queue, block)
            }
        }
        listenedOutputDevice = 0
        deviceListenerBlock = nil
    }

    private func removeListeners() {
        removeDeviceListeners()
        if let block = systemListenerBlock {
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain)
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, block)
        }
    }

    // MARK: - HAL helpers

    private static func systemProperty<T>(_ selector: AudioObjectPropertySelector, _ fallback: T) -> T {
        deviceProperty(AudioObjectID(kAudioObjectSystemObject), selector, fallback)
    }

    private static func deviceProperty<T>(
        _ objectID: AudioObjectID, _ selector: AudioObjectPropertySelector, _ fallback: T,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain
    ) -> T {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
        var value = fallback
        var size = UInt32(MemoryLayout<T>.size)
        let status = withUnsafeMutablePointer(to: &value) {
            AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, $0)
        }
        return status == noErr ? value : fallback
    }

    private static func stringProperty(_ objectID: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, &value)
        guard status == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }
}
