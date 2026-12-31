import CoreBluetooth
import Foundation
import Security

/// Stage 1 minimal link: find the band, open the FE95 V2 session, authenticate
/// with a candidate AuthKey, read battery. No QAIC yet (Stage 2).
/// Protocol facts (FE95/005E/005F, session config, nonce/HMAC handshake,
/// AES-CTR channel payload [0x01, opcode]) follow the Freeband MIT
/// implementation; this file is written for BandGPTSync.
@MainActor
final class BandLink: NSObject, ObservableObject {
    enum Stage: String {
        case idle = "待命"
        case scanning = "尋找手環中"
        case connecting = "連線中"
        case session = "開啟通道中"
        case authenticating = "握手中"
        case authenticated = "握手成功"
        case failed = "失敗"
    }

    @Published var stage: Stage = .idle
    @Published var battery: Int?
    @Published var charging: Bool?
    @Published var bandName: String?
    @Published var log: [String] = []

    private static let fe95 = CBUUID(string: "FE95")
    private static let rxUUID = CBUUID(string: "005E") // notify
    private static let txUUID = CBUUID(string: "005F") // write

    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var rx: CBCharacteristic?
    private var tx: CBCharacteristic?

    private var candidateKeys: [Data] = []
    private var keyIndex = 0
    private var phoneNonce = Data()
    private var keys: MiAuth.SessionKeys?
    private var seq: UInt8 = 0
    private var buffer: [UInt8] = []
    private var sentFrames: [UInt8: Data] = [:]
    private var writeQueue: [Data] = []
    private var timeoutTask: Task<Void, Never>?

    override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: .main,
                                   options: [CBCentralManagerOptionRestoreIdentifierKey: "com.mibandapp.bandgptsync.central"])
    }

    func note(_ text: String) {
        log.append(text)
        if log.count > 200 { log.removeFirst(log.count - 200) }
    }

    /// keys: candidate AuthKeys (Mi Fitness may keep an old binding's key too).
    func connect(candidateKeys: [Data]) {
        guard !candidateKeys.isEmpty else { note("沒有 AuthKey，先選 Mi Fitness 資料夾"); return }
        self.candidateKeys = candidateKeys
        keyIndex = 0
        battery = nil
        guard central.state == .poweredOn else {
            stage = .scanning
            note("等藍牙開啟…")
            return
        }
        beginSearch()
    }

    func disconnect() {
        timeoutTask?.cancel()
        if let peripheral { central.cancelPeripheralConnection(peripheral) }
        central.stopScan()
        stage = .idle
        keys = nil
        note("已斷開")
    }

    private func beginSearch() {
        stage = .scanning
        // Band already connected to this iPhone (normal case): take it over.
        if let found = central.retrieveConnectedPeripherals(withServices: [Self.fe95]).first {
            note("找到已連線手環：\(found.name ?? "?")")
            attach(found)
            return
        }
        note("掃描中（手環連著 iPhone 時不廣播，請確認 Mi Fitness 已關背景）")
        central.scanForPeripherals(withServices: [Self.fe95], options: nil)
        armTimeout(20, "掃描逾時：找不到手環")
    }

    private func attach(_ p: CBPeripheral) {
        central.stopScan()
        peripheral = p
        bandName = p.name
        p.delegate = self
        stage = .connecting
        central.connect(p, options: nil)
        armTimeout(15, "連線逾時")
    }

    private func armTimeout(_ seconds: Double, _ message: String) {
        timeoutTask?.cancel()
        timeoutTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled, let self, self.stage != .authenticated else { return }
            self.fail(message)
        }
    }

    private func fail(_ message: String) {
        note("✗ \(message)")
        stage = .failed
        timeoutTask?.cancel()
        if let peripheral { central.cancelPeripheralConnection(peripheral) }
    }

    // MARK: - Session / auth

    private func startSession() {
        stage = .session
        seq = 0
        buffer = []
        sentFrames = [:]
        keys = nil
        phoneNonce = Data()
        note("→ SessionConfig")
        send(MiFrame.encode(kind: MiFrame.kindSessionConfig, seq: 0, payload: MiFrame.startSessionPayload))
        armTimeout(10, "通道無回應（Mi Fitness 可能佔著通道）")
    }

    private func startAuth() {
        stage = .authenticating
        var nonce = Data(count: 16)
        _ = nonce.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress!) }
        phoneNonce = nonce
        note("→ 握手 1/2（第 \(keyIndex + 1)/\(candidateKeys.count) 把鑰匙）")
        sendCommand(MiAuth.nonceCommand(phoneNonce: nonce), encrypted: false)
        armTimeout(10, "握手無回應")
    }

    private func handle(_ command: PBMessage) {
        let type = command.varints[1] ?? 0
        let subtype = command.varints[2] ?? 0
        switch (type, subtype) {
        case (MiAuth.commandTypeAuth, MiAuth.subtypeNonce):
            guard let verify = command.message(3)?.message(31),
                  let watchNonce = verify.blobs[1], let watchHmac = verify.blobs[2] else {
                fail("手環拒絕握手（Mi Fitness 佔著通道？）")
                return
            }
            guard keyIndex < candidateKeys.count,
                  let result = MiAuth.confirmCommand(authKey: candidateKeys[keyIndex],
                                                     phoneNonce: phoneNonce,
                                                     watchNonce: watchNonce,
                                                     watchHmac: watchHmac,
                                                     deviceName: "BandGPTSync") else {
                if keyIndex + 1 < candidateKeys.count {
                    keyIndex += 1
                    note("這把鑰匙不對，換下一把")
                    startAuth()
                } else {
                    fail("AuthKey 不對（不要解除配對，重新選 Mi Fitness 資料夾）")
                }
                return
            }
            keys = result.keys
            note("→ 握手 2/2")
            sendCommand(result.command, encrypted: false)

        case (MiAuth.commandTypeAuth, MiAuth.subtypeAuth):
            stage = .authenticated
            timeoutTask?.cancel()
            note("✓ 握手成功，讀電量")
            sendCommand(MiAuth.batteryCommand(), encrypted: true)

        case (2, 1):
            if let level = MiAuth.batteryLevel(command) {
                battery = Int(level)
                charging = MiAuth.batteryCharging(command)
                note("✓ 電量 \(level)%\(charging == true ? "（充電中）" : "")")
            }
        default:
            note("← \(type)/\(subtype)（Stage 1 不處理）")
        }
    }

    // MARK: - Framing

    private func sendCommand(_ protobuf: Data, encrypted: Bool) {
        var body = protobuf
        if encrypted, let keys { body = MiCrypto.ctr(key: keys.encryptionKey, protobuf) }
        let payload = Data([0x01, encrypted ? 0x02 : 0x01]) + body
        let frame = MiFrame.encode(kind: MiFrame.kindData, seq: seq, payload: payload)
        sentFrames[seq] = frame
        seq &+= 1
        send(frame)
    }

    private func send(_ frame: Data) {
        guard let peripheral, tx != nil else { return }
        let size = max(20, peripheral.maximumWriteValueLength(for: .withoutResponse))
        var offset = 0
        while offset < frame.count {
            writeQueue.append(frame.subdata(in: offset..<min(offset + size, frame.count)))
            offset += size
        }
        pump()
    }

    private func pump() {
        guard let peripheral, let tx else { return }
        while !writeQueue.isEmpty, peripheral.canSendWriteWithoutResponse {
            peripheral.writeValue(writeQueue.removeFirst(), for: tx, type: .withoutResponse)
        }
    }

    private func receive(_ chunk: Data) {
        buffer.append(contentsOf: chunk)
        for packet in MiFrame.drain(&buffer) {
            switch packet.kind {
            case MiFrame.kindSessionConfig:
                if phoneNonce.isEmpty { startAuth() }
            case MiFrame.kindData:
                send(MiFrame.encode(kind: MiFrame.kindAck, seq: packet.seq, payload: Data()))
                decode(packet)
            case MiFrame.kindNack:
                for s in MiFrame.resendSeqs(next: seq, nack: packet.seq) {
                    if let frame = sentFrames[s] { send(frame) }
                }
            default:
                break
            }
        }
    }

    private func decode(_ packet: MiFrame.Packet) {
        guard packet.payload.count >= 2 else { return }
        let channel = packet.payload[0] & 0x0F
        let opcode = packet.payload[1]
        var body = Data(packet.payload.dropFirst(2))
        if opcode == 2 {
            guard let keys else { return }
            body = MiCrypto.ctr(key: keys.decryptionKey, body)
        }
        guard channel == 1, let command = PBMessage(body) else { return }
        handle(command)
    }
}

extension BandLink: CBCentralManagerDelegate {
    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        Task { @MainActor in
            if central.state == .poweredOn, self.stage == .scanning, self.peripheral == nil {
                self.beginSearch()
            } else if central.state != .poweredOn {
                self.note("藍牙狀態：\(central.state.rawValue)")
            }
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        Task { @MainActor in self.note("背景還原") }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                                    advertisementData: [String: Any], rssi RSSI: NSNumber) {
        Task { @MainActor in
            guard self.stage == .scanning else { return }
            self.note("掃到：\(peripheral.name ?? "?")")
            self.attach(peripheral)
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        Task { @MainActor in
            self.note("已連線，找 FE95")
            peripheral.discoverServices([Self.fe95])
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        Task { @MainActor in self.fail("連線失敗：\(error?.localizedDescription ?? "?")") }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        Task { @MainActor in
            guard self.stage != .idle else { return }
            self.note("已斷線\(error.map { "：\($0.localizedDescription)" } ?? "")")
            if self.stage != .authenticated { self.stage = .failed }
            self.keys = nil
        }
    }
}

extension BandLink: CBPeripheralDelegate {
    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        Task { @MainActor in
            guard let service = peripheral.services?.first(where: { $0.uuid == Self.fe95 }) else {
                self.fail("找不到 FE95 通道")
                return
            }
            peripheral.discoverCharacteristics(nil, for: service)
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        Task { @MainActor in
            let found = service.characteristics ?? []
            // Evidence conflict on 005E/005F direction: trust runtime properties.
            self.rx = found.first { $0.uuid == Self.rxUUID && $0.properties.contains(.notify) }
                ?? found.first { $0.uuid == Self.rxUUID }
            self.tx = found.first { $0.uuid == Self.txUUID && ($0.properties.contains(.writeWithoutResponse) || $0.properties.contains(.write)) }
                ?? found.first { $0.uuid == Self.txUUID }
            guard let rx = self.rx, self.tx != nil else {
                self.fail("FE95 缺 005E/005F（有：\(found.map { $0.uuid.uuidString }.joined(separator: ","))）")
                return
            }
            peripheral.setNotifyValue(true, for: rx)
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        Task { @MainActor in
            guard characteristic.uuid == Self.rxUUID else { return }
            if let error {
                self.fail("訂閱失敗：\(error.localizedDescription)")
            } else if characteristic.isNotifying, self.keys == nil, self.phoneNonce.isEmpty {
                self.startSession()
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard characteristic.uuid == Self.rxUUID, let value = characteristic.value else { return }
        Task { @MainActor in self.receive(value) }
    }

    nonisolated func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        Task { @MainActor in self.pump() }
    }
}
