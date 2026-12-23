import Foundation

/// DDC/CI (MCCS) 패킷 계산. 모니터와 실제로 주고받는 일은 앱 쪽 MonitorInput 이 한다.
public enum DDC {
    /// 입력 소스를 정하는 VCP 코드
    public static let inputSource: UInt8 = 0x60
    /// 모니터 쪽 I2C 주소와 보내는 쪽(호스트) 주소
    public static let chipAddress: UInt32 = 0x37
    public static let dataAddress: UInt32 = 0x51
    private static let destination: UInt8 = 0x6E

    /// "VCP 값 쓰기" 패킷 (길이·명령·코드·값·체크섬). 체크섬은 0x6E ^ 0x51 ^ 나머지 바이트.
    public static func setPacket(vcp: UInt8, value: UInt16) -> [UInt8] {
        withChecksum([0x84, 0x03, vcp, UInt8(value >> 8), UInt8(value & 0xFF)])
    }

    /// "VCP 값 읽기" 요청 패킷
    public static func getPacket(vcp: UInt8) -> [UInt8] {
        withChecksum([0x82, 0x01, vcp])
    }

    private static func withChecksum(_ body: [UInt8]) -> [UInt8] {
        body + [body.reduce(destination ^ UInt8(dataAddress), ^)]
    }

    /// 읽기 응답 (6E 88 02 결과 코드 종류 최대H 최대L 현재H 현재L 체크섬) 에서 현재값과 최댓값을 꺼낸다.
    public static func parseReply(_ bytes: [UInt8], vcp: UInt8) -> (current: Int, max: Int)? {
        guard bytes.count >= 10, bytes[2] == 0x02, bytes[3] == 0x00, bytes[4] == vcp else { return nil }
        return (Int(bytes[8]) << 8 | Int(bytes[9]), Int(bytes[6]) << 8 | Int(bytes[7]))
    }

    /// EDID 의 모니터 이름 설명자(0xFC)를 읽는다.
    public static func edidName(_ edid: [UInt8]) -> String? {
        for offset in stride(from: 54, through: 108, by: 18) where edid.count >= offset + 18 {
            guard edid[offset] == 0, edid[offset + 1] == 0, edid[offset + 3] == 0xFC else { continue }
            let text = edid[(offset + 5)..<(offset + 18)].prefix { $0 != 0x0A }
            let name = String(decoding: text, as: UTF8.self).trimmingCharacters(in: .whitespaces)
            if !name.isEmpty { return name }
        }
        return nil
    }

    /// MCCS 표준 입력값의 이름
    public static func inputName(_ value: Int) -> String? {
        [1: "VGA 1", 2: "VGA 2", 3: "DVI 1", 4: "DVI 2", 15: "DisplayPort 1", 16: "DisplayPort 2",
         17: "HDMI 1", 18: "HDMI 2", 27: "USB-C"][value]
    }
}
