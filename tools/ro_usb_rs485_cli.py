#!/usr/bin/env python3
"""
Консольная утилита для адаптера WeAct Studio USB-RS485 (Linux Orange Pi / macOS / Windows).

Работает через группу dialout (на Orange Pi 5 порт по умолчанию: /dev/ttyRS485).
Зависимость: pip install pyserial

Примеры на Orange Pi 5 (или через обёртку ro-rs485):
  ro-rs485 scan --deep
  ro-rs485 provision-kws --from-addr 1 --to-addr 20
  ro-rs485 provision-ai  --addr 1
  ro-rs485 poll-all
"""
import argparse
import os
import struct
import sys
import time

try:
    import serial
except ImportError:
    serial = None


def crc16_modbus(data: bytes) -> int:
    crc = 0xFFFF
    for b in data:
        crc ^= b
        for _ in range(8):
            crc = ((crc >> 1) ^ 0xA001) if (crc & 1) else (crc >> 1)
    return crc


def pack_crc(payload: bytes) -> bytes:
    c = crc16_modbus(payload)
    return payload + bytes([c & 0xFF, (c >> 8) & 0xFF])


def check_crc(adu: bytes) -> bool:
    if len(adu) < 4:
        return False
    return crc16_modbus(adu[:-2]) == (adu[-2] | (adu[-1] << 8))


def build_read(slave: int, fc: int, reg: int, count: int) -> bytes:
    return pack_crc(struct.pack(">BBHH", slave, fc, reg, count))


def build_write_single(slave: int, reg: int, val: int) -> bytes:
    return pack_crc(struct.pack(">BBHH", slave, 0x06, reg, val))


def build_write_multi(slave: int, reg: int, values: list[int]) -> bytes:
    hdr = struct.pack(">BBHHB", slave, 0x10, reg, len(values), len(values) * 2)
    body = b"".join(struct.pack(">H", v) for v in values)
    return pack_crc(hdr + body)


def transact(ser, req: bytes, expected_len: int) -> bytes:
    ser.reset_input_buffer()
    ser.write(req)
    ser.flush()
    rx = ser.read(expected_len)
    return rx if check_crc(rx) else b""


def read_regs(ser, slave: int, fc: int, reg: int, count: int) -> list[int] | None:
    rx = transact(ser, build_read(slave, fc, reg, count), 3 + count * 2 + 2)
    if len(rx) != 3 + count * 2 + 2 or rx[0] != slave or rx[1] != fc:
        return None
    return [struct.unpack(">H", rx[3 + i * 2 : 5 + i * 2])[0] for i in range(count)]


def regs_to_float_ws(r0: int, r1: int) -> float:
    return struct.unpack("<f", struct.pack("<HH", r0, r1))[0]


def open_port(port: str, baud: int, parity: str, stopbits: int):
    if serial is None:
        sys.exit("Установите pyserial: pip install pyserial")
    p_map = {"N": serial.PARITY_NONE, "E": serial.PARITY_EVEN, "O": serial.PARITY_ODD}
    sb_map = {1: serial.STOPBITS_ONE, 2: serial.STOPBITS_TWO}
    return serial.Serial(
        port=port,
        baudrate=baud,
        bytesize=8,
        parity=p_map[parity],
        stopbits=sb_map[stopbits],
        timeout=0.22,
    )


def cmd_scan(args):
    profiles = [(9600, "N", 2)]
    if args.deep:
        profiles.extend([(9600, "N", 1), (19200, "E", 1), (19200, "N", 2), (9600, "E", 1)])

    addrs = [1, 2, 5, 10, 11, 20]
    for baud, par, sb in profiles:
        print(f"\n=== Профиль {baud} 8{par}{sb} ===")
        with open_port(args.port, baud, par, sb) as ser:
            time.sleep(0.03)
            for a in addrs:
                fw = read_regs(ser, a, 0x03, 0x8000, 1)
                kws = read_regs(ser, a, 0x03, 0x000C, 1)
                if fw is not None and kws is not None:
                    print(f"  [!] Slave {a}: КОНФЛИКТ Waveshare AI + KWS-306L!")
                elif fw is not None:
                    modes = read_regs(ser, a, 0x03, 0x1000, 8) or []
                    ok_m = all(m == 3 for m in modes) and len(modes) == 8
                    print(f"  [+] Slave {a}: Waveshare AI 8CH (FW V{fw[0]//100}.{fw[0]%100:02d}, 4-20мА={'OK' if ok_m else 'НЕТ'})")
                elif kws is not None and (kws[0] & 0xFF) == a:
                    u = read_regs(ser, a, 0x03, 0x000E, 3) or [0, 0, 0]
                    print(f"  [+] Slave {a}: KWS-306L (U={u[0]/100:.1f}/{u[1]/100:.1f}/{u[2]/100:.1f} В)")
                elif (q := read_regs(ser, a, 0x03, 0x0000, 8)) and read_regs(ser, a, 0x03, 0x0036, 8):
                    q1 = regs_to_float_ws(q[0], q[1])
                    print(f"  [+] Slave {a}: ТЕСС УРЖ2КМ (Q1={q1:.2f} м³/ч)")
                elif (sl6 := read_regs(ser, a, 0x03, 0x0000, 6)):
                    s1 = ((sl6[1] << 16) | sl6[0]) / 100.0
                    s2 = ((sl6[4] << 16) | sl6[3]) / 100.0
                    print(f"  [+] Slave {a}: СЛ21-201 2-кан. (σ1={s1:.1f}, σ2={s2:.1f} мкСм/см)")
                elif (sl3 := read_regs(ser, a, 0x03, 0x0000, 3)):
                    s3 = ((sl3[1] << 16) | sl3[0]) / 100.0
                    print(f"  [+] Slave {a}: СЛ21-101 1-кан. (σ3={s3:.2f} мкСм/см)")


def cmd_provision_kws(args):
    with open_port(args.port, 9600, "N", 2) as ser:
        if args.from_addr == 1 and read_regs(ser, 1, 0x03, 0x8000, 1) is not None:
            sys.exit("ОШИБКА: на адресе 1 отвечает Waveshare AI! Отключите его провод A+ перед привязкой KWS-306L.")
        if read_regs(ser, args.from_addr, 0x03, 0x000C, 1) is None:
            sys.exit(f"KWS-306L не ответил на адресе {args.from_addr}")
        new_cfg = (0x02 << 8) | args.to_addr
        transact(ser, build_write_single(args.from_addr, 0x000C, new_cfg), 8)
        time.sleep(0.35)
        u = read_regs(ser, args.to_addr, 0x03, 0x000E, 3)
        if u:
            print(f"ГОТОВО: KWS-306L переведён на Slave {args.to_addr} (U={u[0]/100:.1f}/{u[1]/100:.1f}/{u[2]/100:.1f} В)")
        else:
            sys.exit("Не удалось подтвердить ответ KWS-306L по новому адресу")


def cmd_provision_ai(args):
    with open_port(args.port, 9600, "N", 2) as ser:
        if read_regs(ser, args.addr, 0x03, 0x8000, 1) is None:
            sys.exit(f"Waveshare AI не ответил на адресе {args.addr}")
        transact(ser, build_write_multi(args.addr, 0x1000, [0x0003] * 8), 8)
        time.sleep(0.2)
        modes = read_regs(ser, args.addr, 0x03, 0x1000, 8)
        print(f"ГОТОВО: режимы 8 каналов Waveshare AI = {modes}")


def cmd_poll_all(args):
    with open_port(args.port, 9600, "N", 2) as ser:
        ai = read_regs(ser, 1, 0x04, 0x0000, 8)
        q = read_regs(ser, 2, 0x03, 0x0000, 8)
        s10 = read_regs(ser, 10, 0x03, 0x0000, 6)
        s11 = read_regs(ser, 11, 0x03, 0x0000, 3)
        kws = read_regs(ser, 20, 0x03, 0x000E, 50)
        print(f"#1  Waveshare AI : {'OK ' + str([round(x/1000,2) for x in ai[:5]]) + ' мА' if ai else 'НЕТ ОТВЕТА'}")
        print(f"#2  УРЖ2КМ       : {'OK Q1=' + f'{regs_to_float_ws(q[0],q[1]):.2f} м³/ч' if q else 'НЕТ ОТВЕТА'}")
        print(f"#10 СЛ21-201     : {'OK σ1=' + f'{((s10[1]<<16)|s10[0])/100:.1f} мкСм' if s10 else 'НЕТ ОТВЕТА'}")
        print(f"#11 СЛ21-101     : {'OK σ3=' + f'{((s11[1]<<16)|s11[0])/100:.2f} мкСм' if s11 else 'НЕТ ОТВЕТА'}")
        print(f"#20 KWS-306L     : {'OK Ua=' + f'{kws[0]/100:.1f} В' if kws else 'НЕТ ОТВЕТА'}")


def main():
    default_port = os.environ.get("RO_RS485_PORT", "/dev/ttyRS485")
    ap = argparse.ArgumentParser(description="Утилита WeAct USB-RS485 для сети RO_system (9600 8N2)")
    ap.add_argument(
        "--port",
        default=default_port,
        help=f"Последовательный порт (по умолчанию: {default_port})",
    )
    sub = ap.add_subparsers(dest="cmd", required=True)

    p_sc = sub.add_parser("scan", help="Сканирование шины RS-485")
    p_sc.add_argument("--deep", action="store_true", help="Искать и на заводских скоростях (19200 8E1 и др.)")
    p_sc.set_defaults(func=cmd_scan)

    p_kws = sub.add_parser("provision-kws", help="Смена адреса KWS-306L (1 -> 20)")
    p_kws.add_argument("--from-addr", type=int, default=1)
    p_kws.add_argument("--to-addr", type=int, default=20)
    p_kws.set_defaults(func=cmd_provision_kws)

    p_ai = sub.add_parser("provision-ai", help="Перевод 8 каналов Waveshare AI в 4-20 мА")
    p_ai.add_argument("--addr", type=int, default=1)
    p_ai.set_defaults(func=cmd_provision_ai)

    p_pl = sub.add_parser("poll-all", help="Проверка всех 5 приборов целевой сети 9600 8N2")
    p_pl.set_defaults(func=cmd_poll_all)

    args = ap.parse_args()
    args.func(args)


if __name__ == "__main__":
    main()
