package atelier.util

import std.time.{DateTime, TimeZone}

// 当前时间的 ISO 8601 表示（UTC，秒精度，Z 结尾）。
//
// 会话元数据（ACP 映射表的 createdAt / updatedAt）用它打时间戳，理由有两条：
// 1) session/list 的排序与分页游标都按**字符串**比较，只有同一时区的 ISO 串才与时间顺序一致；
// 2) 本地时区会随机器/夏令时变化，落库的元数据不该因换机器而错序。
public func isoUtcNow(): String {
    let d = DateTime.now(timeZone: TimeZone.UTC)
    padInt(d.year, 4) + "-" + padInt(d.month.toInteger(), 2) + "-" + padInt(d.dayOfMonth, 2) +
        "T" + padInt(d.hour, 2) + ":" + padInt(d.minute, 2) + ":" + padInt(d.second, 2) + "Z"
}

// 左补零到指定宽度（只用于十进制整数，字符都是 ASCII，按字节比较安全）
func padInt(v: Int64, width: Int64): String {
    var s = v.toString()
    while (s.size < width) { s = "0" + s }
    s
}
