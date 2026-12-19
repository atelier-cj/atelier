package atelier.tool.builtin

import std.fs.*
import std.collection.*
import stdx.encoding.json.stream.*
import jsonvalue.*
import atelier.tool.*

/** 单次 read_file 的默认上限：与 pi 的 read 对齐，防止大文件一次性塞进上下文。 */
public let READ_FILE_MAX_LINES: Int64 = 2000
public let READ_FILE_MAX_BYTES: Int64 = 50 * 1024

public class ReadFileTool <: Tool {
    public func name(): String { "read_file" }
    public func description(): String {
        "Read file content from disk. Returns text content with line numbers. "
            + "Supports offset (0-indexed) and limit for pagination. "
            + "Output is truncated to 2000 lines or 50KB (whichever is hit first); "
            + "use the next offset shown in the truncation notice to continue."
    }
    public func schema(): JsonValue {
        SchemaBuilder()
            .addString("path", "File path to read (relative to working directory)", required: true)
            .addInteger("offset", "Line number to start from (0-indexed)")
            .addInteger("limit", "Maximum number of lines to return")
            .build()
    }
    public func execute(ctx: ToolContext, args: JsonValue): ToolResult {
        let p = match (args) {
            case JsonValue.String(s) => JsonValue.toObject<ReadArgs>(JsonValue.parse(s))
            case _ => JsonValue.toObject<ReadArgs>(args)
        }
        let fullPath = resolveToolPath(ctx.workDir, p.path)
        if (!exists(fullPath)) {
            return ToolResult("File not found: ${p.path}", None, true, false)
        }
        let bytes = try { File.readFrom(fullPath) } catch (e: Exception) {
            return ToolResult("Failed to read file: ${e.message}", None, true, false)
        }
        let content: String = String.fromUtf8(bytes)
        let lines = content.split("\n")
        let totalLines = lines.size
        let startIdx: Int64 = if (p.offset < 0) { 0 } else if (p.offset >= totalLines) { totalLines - 1 } else { p.offset }
        var endIdx: Int64 = if (p.limit < 0) { totalLines } else {
            let candidate = startIdx + p.limit
            if (candidate > totalLines) { totalLines } else { candidate }
        }
        let limitedByParam = endIdx < totalLines

        // 单行就超过字节上限：不截断半行，直接告诉模型怎么取这一行。
        if (startIdx < totalLines && lines[startIdx].size > READ_FILE_MAX_BYTES) {
            let n = startIdx + 1
            return ToolResult("Line ${n} is ${lines[startIdx].size} bytes, exceeds ${READ_FILE_MAX_BYTES} bytes limit. "
                + "Use bash: sed -n '${n}p' <path> | head -c ${READ_FILE_MAX_BYTES}", None, false, false)
        }

        var limitedByMax = false
        var truncatedBy = ""
        if (endIdx - startIdx > READ_FILE_MAX_LINES) {
            endIdx = startIdx + READ_FILE_MAX_LINES
            limitedByMax = true
            truncatedBy = "lines"
        }
        // 字节上限按原始内容计（换行也计入）；行号是显示附加，不改变有效内容边界。
        var cut: Int64 = startIdx
        var usedBytes: Int64 = 0
        while (cut < endIdx) {
            let lineBytes = lines[cut].size + (if (cut > startIdx) { 1 } else { 0 })
            if (usedBytes + lineBytes > READ_FILE_MAX_BYTES) {
                limitedByMax = true
                truncatedBy = "bytes"
                break
            }
            usedBytes += lineBytes
            cut++
        }
        if (cut < endIdx) { endIdx = cut }

        let output = StringBuilder()
        var idx = startIdx
        while (idx < endIdx) {
            output.append("${idx + 1}: ${lines[Int64(idx)]}")
            if (idx < endIdx - 1) { output.append("\n") }
            idx = idx + 1
        }
        if (endIdx < totalLines && endIdx > startIdx) {
            if (limitedByMax) {
                let reason = if (truncatedBy == "bytes") { " (50KB limit)" } else { "" }
                output.append("\n\n[Showing lines ${startIdx + 1}-${endIdx} of ${totalLines}${reason}. "
                    + "Use offset=${endIdx} to continue.]")
            } else if (limitedByParam) {
                output.append("\n\n[${totalLines - endIdx} more lines in file. Use offset=${endIdx} to continue.]")
            }
        }
        ToolResult(output.toString(), None, false, false)
    }
    public func executionMode(): ToolExecutionMode { ToolExecutionMode.Parallel }
}

struct ReadArgs <: JsonDeserializable<ReadArgs> {
    var path: String = ""
    var offset: Int64 = 0
    var limit: Int64 = -1
    public init() {}
    public static func fromJson(r: JsonReader): ReadArgs {
        var res = ReadArgs()
        r.startObject()
        while (r.peek() != EndObject) {
            match (r.readName()) {
                case "path" => res.path = r.readValue<String>()
                case "offset" => res.offset = r.readValue<Int64>()
                case "limit" => res.limit = r.readValue<Int64>()
                case _ => r.skip()
            }
        }
        r.endObject()
        res
    }
}
