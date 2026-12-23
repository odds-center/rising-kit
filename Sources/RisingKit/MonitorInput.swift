import Foundation
import IOKit
import RisingKitCore

/// 외부 모니터의 입력 소스를 DDC/CI 로 바꾼다 (모니터 하나를 맥과 다른 컴퓨터가 같이 쓸 때).
/// Apple Silicon 의 IOAVService 비공개 함수를 쓴다. Intel 맥에서는 동작하지 않는다.
enum MonitorInput {
    struct Display {
        let name: String
        let service: CFTypeRef
    }

    struct Failure: Error { let message: String }

    private typealias CreateFn = @convention(c) (CFAllocator?, io_service_t) -> Unmanaged<CFTypeRef>?
    private typealias I2CFn = @convention(c) (CFTypeRef, UInt32, UInt32, UnsafeMutablePointer<UInt8>, UInt32) -> IOReturn
    private typealias EDIDFn = @convention(c) (CFTypeRef, UnsafeMutablePointer<Unmanaged<CFData>?>) -> IOReturn

    /// 비공개 함수는 링크하지 않고 실행 중에 찾는다 (없는 기기에서도 앱이 뜨도록).
    private static let api: (create: CreateFn, write: I2CFn, read: I2CFn, edid: EDIDFn?)? = {
        let handle = dlopen(nil, RTLD_NOW)
        guard let c = dlsym(handle, "IOAVServiceCreateWithService"),
              let w = dlsym(handle, "IOAVServiceWriteI2C"),
              let r = dlsym(handle, "IOAVServiceReadI2C") else { return nil }
        return (unsafeBitCast(c, to: CreateFn.self), unsafeBitCast(w, to: I2CFn.self),
                unsafeBitCast(r, to: I2CFn.self),
                dlsym(handle, "IOAVServiceCopyEDID").map { unsafeBitCast($0, to: EDIDFn.self) })
    }()

    /// 설정에 정한 입력값 (기본 DisplayPort 1)
    static var targetInput: Int { ConfigStore.shared.config.monitorInput }

    /// 연결된 외부 모니터들
    static func externals() -> [Display] {
        guard let api else { return [] }
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("DCPAVServiceProxy"), &iterator)
                == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iterator) }
        var result: [Display] = []
        while case let entry = IOIteratorNext(iterator), entry != 0 {
            defer { IOObjectRelease(entry) }
            let location = IORegistryEntryCreateCFProperty(entry, "Location" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? String
            guard location == "External", let service = api.create(kCFAllocatorDefault, entry)?.takeRetainedValue()
            else { continue }
            var name = "외부 모니터 \(result.count + 1)"
            var edid: Unmanaged<CFData>?
            if let copy = api.edid, copy(service, &edid) == kIOReturnSuccess,
               let data = edid?.takeRetainedValue() as Data?, let found = DDC.edidName([UInt8](data)) {
                name = found
            }
            result.append(Display(name: name, service: service))
        }
        return result
    }

    /// 입력을 value 로 바꾼다. display 를 주면 이름에 그 글자가 든 모니터만. 바꾼 모니터 이름을 돌려준다.
    static func switchInput(to value: Int, display: String? = nil) -> Result<[String], Failure> {
        guard let api else {
            return .failure(Failure(message: "이 맥에서는 모니터 입력 전환을 쓸 수 없습니다 (Apple Silicon 맥에서만 동작)."))
        }
        guard (0...0xFFFF).contains(value) else { return .failure(Failure(message: "입력값은 0~65535 사이여야 합니다.")) }
        let filter = (display ?? ConfigStore.shared.config.monitorName)?.trimmingCharacters(in: .whitespaces)
        var targets = externals()
        guard !targets.isEmpty else { return .failure(Failure(message: "연결된 외부 모니터가 없습니다.")) }
        if let filter, !filter.isEmpty {
            targets = targets.filter { $0.name.localizedCaseInsensitiveContains(filter) }
            guard !targets.isEmpty else {
                return .failure(Failure(message: "이름에 \"\(filter)\" 가 든 모니터가 없습니다. 연결된 모니터: "
                                        + externals().map(\.name).joined(separator: ", ")))
            }
        }
        var switched: [String] = []
        for target in targets {
            var ok = false
            // DDC 는 가끔 명령을 놓치므로 두 번 보낸다 (같은 값이라 두 번 받아도 문제없다).
            for _ in 0..<2 {
                var packet = DDC.setPacket(vcp: DDC.inputSource, value: UInt16(value))
                if api.write(target.service, DDC.chipAddress, DDC.dataAddress, &packet, UInt32(packet.count))
                    == kIOReturnSuccess { ok = true }
                usleep(20_000)
            }
            if ok { switched.append(target.name) }
        }
        guard !switched.isEmpty else {
            return .failure(Failure(message: "모니터가 명령을 받지 않았습니다. 모니터 메뉴에서 DDC/CI 를 켜 주세요. "
                                    + "맥북 본체 HDMI 포트는 DDC 가 안 될 수 있어 USB-C 케이블·어댑터를 권합니다."))
        }
        return .success(switched)
    }

    /// 지금 입력값을 읽어 본다. 많은 모니터·포트가 읽기를 지원하지 않으므로 nil 이 흔하다.
    static func currentInput(of display: Display) -> Int? {
        guard let api else { return nil }
        for _ in 0..<3 {
            var request = DDC.getPacket(vcp: DDC.inputSource)
            guard api.write(display.service, DDC.chipAddress, DDC.dataAddress, &request, UInt32(request.count))
                    == kIOReturnSuccess else { continue }
            usleep(50_000)
            var reply = [UInt8](repeating: 0, count: 12)
            if api.read(display.service, DDC.chipAddress, 0, &reply, UInt32(reply.count)) == kIOReturnSuccess,
               let parsed = DDC.parseReply(reply, vcp: DDC.inputSource) {
                return parsed.current
            }
            usleep(50_000)
        }
        return nil
    }

    /// 단축키·메뉴에서: 설정한 입력으로 넘기고 결과를 토스트로 알린다.
    static func switchAndReport() {
        DispatchQueue.global(qos: .userInitiated).async {
            let value = targetInput
            let label = DDC.inputName(value) ?? "입력 \(value)"
            let result = switchInput(to: value)
            DispatchQueue.main.async {
                switch result {
                case .success:
                    Toast.show("모니터를 \(label) 로 넘겼습니다", symbol: "display.2")
                case .failure(let error):
                    Toast.show(error.message, symbol: "exclamationmark.triangle")
                }
            }
        }
    }
}
