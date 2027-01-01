### 缺陷修复

- `stdx.syntax` 解析只含换行符的词法单元序列时返回 `None`，不再抛出 `UnsupportedException`。
- JSON 写入器在缩进较长时不再越过缓冲区末尾，避免写入 `null`、`true` 或 `false` 时抛出 `IndexOutOfBoundsException`。
- CHIR 浮点字面量按二进制位区分，`0.0` 与 `-0.0` 不再混用，重复查询 `NaN` 也不会增加缓存项。
- tar 读取器支持以 base-256 编码的用户和组 ID，并能读取长文件名在多字节字符中间被截断的归档。写入负数字段时会报错，不再生成无效的文件头。
- HTTP/2 服务器在传输过程中调小流窗口时，客户端会等待窗口恢复后再继续发送请求体，不再抛出 `NegativeArraySizeException`。
