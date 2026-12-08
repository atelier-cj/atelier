package atelier.util

// ISO 时间戳只用来看/排序：形状固定、UTC、字符串序 = 时间序
@Test
func time_isoUtcNowIsSortable() {
    let a = isoUtcNow()
    let b = isoUtcNow()
    @Expect(Int64(a.size), Int64(20))
    @Expect(a.endsWith("Z"), true)
    @Expect(a.contains("T"), true)
    // 同一秒内相等也允许（比较不能反）
    @Expect(a <= b, true)
}
