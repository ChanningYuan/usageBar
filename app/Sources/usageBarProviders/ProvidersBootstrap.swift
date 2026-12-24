import Foundation
import usageBarCore

/// 把所有 provider 注册到 Core 的 Registry。
///
/// 主 App 启动时调用一次:`UsageBarProviders.registerAll()`。
///
/// 注册顺序 = UI 默认渲染顺序(Settings 关闭某项后该行不渲染,但顺序不变):
///   1. Claude 系(family="claude"):Claude Code → Cowork(共 2 个实例)
///   2. Qoder 系(family="qoder"):CLI → IDE(共 2 个实例)
///       - CLI 读 ~/.qoder/projects/.../*.jsonl(旧 transcript) + ~/.qoder/logs/sessions/**/segments/*.jsonl(新源)
///       - IDE 读 SharedClientCache SQLite(chat_message.token_info)
///       - ⚠️ QoderWork 已于 v0.3.33 下架(由千问办公替代),悟空同批下架
///   3. 千问办公(独立,读 ~/.qwenworkcn/logs/sessions/**/segments/*.jsonl)
///      豆包工作(独立,v0.3.45;只有积分没有 token,联网同步在 DoubaoWorkStore,本 provider 只把本地镜像写进账本)
///   4. Codex(独立)
///   5. WorkBuddy(独立,读 ~/.workbuddy/projects/.../*.jsonl 的 providerData.rawUsage)
///   6. OpenCode
///   7. DeepSeek Harness(dsh,读 ~/.dsh/sessions 的压缩日志)→ Antigravity(反重力,读 ~/.gemini 下的对话库),v0.3.51 加
///   8. Pi（本机会话日志）
///
/// ⚠️ **v0.3.33 下架了 4 个 provider**：QoderWork / 悟空(由千问办公替代)、
/// OpenClaw / Hermes Agent(本机未使用)。v0.3.45 加豆包工作。v0.3.49 下架 Cursor(用量只能联网拿)。v0.3.51 加 dsh 与反重力,加 Pi 后共 12 个实例。
/// 下架 = 从本列表摘掉 + 删 provider 实现 + 清 UsageView 元信息/图标分支 + 清详情声明表；
/// 历史数据随 schemaVersion 9 的重扫一并清出,不留置灰行。
/// ⚠️ Cursor(v0.3.49)没有 bump schemaVersion:它的历史条目留在账本里不删,只是不再有 provider 读它、列表不显示。
///
/// 固定 provider 列表，避免运行时动态发现的复杂度。
public enum UsageBarProviders {
    public static func registerAll() {
        let providers: [any UsageProvider] = [
            // Claude family
            ClaudeCodeProvider(),
            // Claude Cowork(桌面端,扫 local-agent-mode-sessions 下的 transcript)
            CoworkProvider(),
            // Qoder family(CLI/IDE 本地直读,零配置)
            QoderCliProvider(),
            QoderIdeProvider(),
            // 独立 provider
            QwenWorkProvider(),
            DoubaoWorkProvider(),
            CodexProvider(),
            WorkBuddyProvider(),
            OpenCodeProvider(),
            DshProvider(),
            AntigravityProvider(),
            PiProvider(),
        ]

        ProviderRegistry.register(providers)
    }
}
