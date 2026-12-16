package atelier.tool.builtin

import std.fs.*
import std.io.*
import std.process.*
import std.collection.*
import jsonvalue.*
import atelier.tool.*

/**
 * Execute a shell command.
 * Supports optional timeout in milliseconds.
 */
public class BashTool <: Tool {
    public func name(): String {
        "bash"
    }

    public func description(): String {
        "Execute a shell command and return its stdout output. Supports optional timeout. " +
            "For long-running work (builds, tests, servers), set background:true: this returns " +
            "immediately and the result arrives later as a separate message, while the current " +
            "turn continues. Do not self-background with nohup/& inside a foreground call."
    }

    public func schema(): JsonValue {
        SchemaBuilder()
            .addString("command", "Shell command to execute", required: true)
            .addInteger("timeout", "Timeout in milliseconds (optional)")
            .addBoolean("background",
                "Run in background: return immediately and deliver the result later " +
                "(optional; useful for long builds/tests so the conversation is not blocked)")
            .build()
    }

    public func execute(ctx: ToolContext, args: JsonValue): ToolResult {
        let command: String = match (args["command"]) {
            case Some(JsonValue.String(s)) => s
            case _ => return ToolResult("Missing required parameter: command", None, true, false)
        }
        let timeoutMs: Int64 = match (args["timeout"]) {
            case Some(JsonValue.Number(n)) => Int64(n)
            case _ => 0
        }
        let hasTimeout: Bool = match (args["timeout"]) {
            case Some(_) => true
            case None => false
        }

        // 后台模式：立刻返回"已提交"，命令在宿主安排的后台线程里跑，跑完再回填。
        //
        // 为什么需要它：同步执行会让整个 loop 卡住，常驻助手在这期间收不到任何新输入。
        // 没有后台通道时**必须回退同步执行**——不能因为宿主没实现就静默不干活。
        let wantBackground: Bool = match (args["background"]) {
            case Some(JsonValue.Boolean(b)) => b
            case _ => false
        }

        // Determine working directory
        let workDirPath: ?Path
        if (ctx.workDir == "") {
            workDirPath = None
        } else {
            let p = try {
                Path(ctx.workDir)
            } catch (_: Exception) {
                return ToolResult("Invalid working directory path", None, true, false)
            }
            workDirPath = Some(p)
        }

        if (wantBackground) {
            let reqId = newAsyncRequestId(ctx.toolCallId)
            let capturedCmd = command
            let capturedWorkDir = workDirPath
            let work: BackgroundWork = { =>
                let r = runCommandSync(capturedCmd, capturedWorkDir, hasTimeout, timeoutMs)
                (r.text, r.isError)
            }
            if (ctx.submitBackground(reqId, "bash", work)) {
                // 返回**普通**工具结果，不返回 external：external 会挂起整个 run，
                // 同一批后续工具被标成"未执行"，模型也要等结果回来才能续跑。
                // 后台任务完成后由宿主另起一条消息/回合把结果送回来。
                return ToolResult(
                    "命令已提交后台执行，结果稍后作为新消息送达（当前回合继续）。",
                    None, false, false)
            }
            // 没有后台通道：回退同步执行（下面的正常路径）
        }

        return runCommandSync(command, workDirPath, hasTimeout, timeoutMs)
    }

    public func executionMode(): ToolExecutionMode {
        ToolExecutionMode.Sequential
    }
}

// 同步执行一条命令（前台路径与后台工作体共用同一份实现）。
//
// 抽出来的理由：后台模式不能有**第二份**执行逻辑——两份实现迟早分叉，
// 而"后台跑出来的结果和前台不一致"是最难查的那类问题。
// 启动子进程前，关掉从父进程继承来的非标准 fd。
//
// 子进程默认会继承父进程所有未设 CLOEXEC 的 fd（本仓实测：liveboard 的配置/历史数据库
// fd、以及工具输出管道的写端都会被带进 bash）。前台工具用 executeWithOutput 读管道到
// EOF；只要后台守护进程还握着那条管道，工具就永远不返回。更严重的是，守护进程会继续
// 持有 liveboard 的数据库 fd，破坏"单写者"的前提。
//
// 标准 fd（0/1/2）要留给工具自己的输入输出；255 是部分 shell 的脚本 fd，也不动。
// /proc 不存在时（非 Linux）跳过，不影响命令本身。
func closeInheritedFdsPrefix(): String {
    "if [ -d /proc/$$/fd ]; then " +
        "for _inherited_fd in /proc/$$/fd/*; do " +
        "_n=$(basename \"$_inherited_fd\"); " +
        "case \"$_n\" in 0|1|2|255) ;; " +
        "*) eval \"exec $_n>&-\" 2>/dev/null || true;; esac; " +
        "done; fi\n"
}

func runCommandSync(command: String, workDirPath: ?Path,
    hasTimeout: Bool, timeoutMs: Int64): ToolResult {
    // 无论同步还是后台执行，都在同一个入口做 fd 隔离：两份执行路径各加一次迟早会漏。
    let wrapped = closeInheritedFdsPrefix() + command
    if (hasTimeout && timeoutMs > 0) {
        let proc = try {
            launch("bash", ["-c", wrapped],
                workingDirectory: workDirPath,
                stdOut: ProcessRedirect.Pipe,
                stdErr: ProcessRedirect.Pipe)
        } catch (e: Exception) {
            return ToolResult("Failed to execute command: ${e.message}", None, true, false)
        }

        // **先起读线程，再等进程退出**。
        //
        // 顺序反了就是"带 timeout 的 bash 永远返回空"：进程退出后管道已被收掉，
        // 再去 readToEnd() 读到的是空串——没有输出、没有报错、也没有 exit code，
        // 与"命令本来没有输出"完全不可区分。实测（同一拍内对照）：
        //   bash("echo A")             → A      ✓
        //   bash("echo B", timeout=…)  → （空）  ✗
        // 只有传了 timeout 才坏，所以一直被误判成"通道断了"。
        let outJob = spawn { readAllFromPipeSafe(proc.stdOutPipe, "stdout") }
        let errJob = spawn { readAllFromPipeSafe(proc.stdErrPipe, "stderr") }
        let timeoutDuration = timeoutMs * Duration.millisecond
        var exitCode: Int64 = 0
        var timedOut = false
        try {
            exitCode = proc.wait(timeout: timeoutDuration)
        } catch (e: Exception) {
            // 超时：文档规定 wait(timeout:) 超时抛异常。进程还在，读线程会一直等——
            // 必须杀掉它，否则两条读线程永远挂在管道上。
            timedOut = true
            try {
                proc.terminate(force: true)
            } catch (_: Exception) {}
            // **不再补一个阻塞 wait**：实测那样会让工具卡到 5 分钟（子进程被杀，
            // 但它拉起的孙进程还占着管道，等到超时上限）。杀掉就够，收尾交给读线程：
            // 关掉读端让 readToEnd 立刻返回，已经读到的内容保留。
            // 读端关不掉（InputStream 没有 close）：靠"不补 wait"避免卡住，
            // 读线程在子进程被杀、管道 EOF 后自然收尾。
        }

        let stdout = outJob.get()
        let stderr = errJob.get()
        if (timedOut) {
            return ToolResult("命令超时（${timeoutMs}ms），已强制结束。\n" + stdout
                + (if (stderr == "") { "" } else { "\n[stderr]\n" + stderr }),
                None, true, false)
        }
        return buildCommandResult(exitCode, stdout, stderr)
    }
    // Use executeWithOutput for simple case (no timeout)
    let (exitCode, stdoutBytes, stderrBytes) = try {
        executeWithOutput("bash", ["-c", wrapped],
            workingDirectory: workDirPath)
    } catch (e: Exception) {
        return ToolResult("Failed to execute command: ${e.message}", None, true, false)
    }

    let stdout = String.fromUtf8(stdoutBytes)
    let stderr = String.fromUtf8(stderrBytes)

    buildCommandResult(exitCode, stdout, stderr)
}

func readAllFromPipe(inputStream: InputStream): String {
    let reader = StringReader(inputStream)
    reader.readToEnd()
}

// 读管道不抛：失败降级成空串，但**留一条日志**（工具执行面不能让异常穿透）
func readAllFromPipeSafe(inputStream: InputStream, which: String): String {
    try {
        readAllFromPipe(inputStream)
    } catch (e: Exception) {
        eprintln("[atelier] bash ${which} pipe read failed: ${e.toString()}")
        ""
    }
}

func buildCommandResult(exitCode: Int64, stdout: String, stderr: String): ToolResult {
    let output = StringBuilder()
    output.append(stdout)
    if (stderr != "") {
        if (stdout != "") { output.append("\n") }
        output.append("[stderr]\n${stderr}")
    }

    let isError = exitCode != 0
    ToolResult(output.toString(), None, isError, false)
}
