import { useEffect, useState } from "react";
import { invoke } from "@tauri-apps/api/core";

export interface AmfFrcConfig {
  useAmfFrc: boolean;
  defaultOn: boolean;
  profile: "auto" | "low" | "high" | "super";
  mvSearch: "native" | "performance";
  fallback: boolean;
  futureFrame: boolean;
  indicator: boolean;
  maxFps4k: number;
  maxFps2k: number;
  maxFps1080p: number;
  maxFps720p: number;
}

const DEFAULT_AMF_CONFIG: AmfFrcConfig = {
  useAmfFrc: true,
  defaultOn: true,
  profile: "high",
  mvSearch: "native",
  fallback: false,
  futureFrame: true,
  indicator: false,
  maxFps4k: 31,
  maxFps2k: 31,
  maxFps1080p: 61,
  maxFps720p: 61,
};

const PROFILE_OPTIONS: ReadonlyArray<readonly [AmfFrcConfig["profile"], string, string]> = [
  ["auto", "自动 (auto)", "≤1440p 自动选 high，以上选 super"],
  ["low", "低 (low)", "最少运动搜索层级，极低功耗"],
  ["high", "高 (high·推荐)", "780M 核显画质与流畅度最均衡"],
  ["super", "超高 (super)", "最多搜索层级，4K 复杂画面核显负载较高"],
];

const MV_SEARCH_OPTIONS: ReadonlyArray<readonly [AmfFrcConfig["mvSearch"], string, string]> = [
  ["native", "原分辨率搜索 (native·推荐)", "按视频原始分辨率搜索运动矢量，细节和边缘更稳"],
  ["performance", "性能降采样 (performance)", "先降采样再搜索运动矢量，明显减轻 780M 核显与内存带宽压力"],
];

const RESOLUTION_RULES: ReadonlyArray<{
  key: "maxFps4k" | "maxFps2k" | "maxFps1080p" | "maxFps720p";
  label: string;
  note: string;
  options: ReadonlyArray<readonly [number, string]>;
}> = [
  {
    key: "maxFps4k",
    label: "4K (>1440p，含 21:9 电影)",
    note: "8840U/780M 推荐 ≤30fps（4K 24/30→48/60 帧，遇到 4K 60 帧自动跳过不补帧）",
    options: [
      [0, "不补帧"],
      [26, "≤25fps"],
      [31, "≤30fps（推荐）"],
      [61, "≤60fps"],
      [999, "不限"],
    ],
  },
  {
    key: "maxFps2k",
    label: "2K (1440p)",
    note: "推荐 ≤30fps；若片源为 60fps 且核显余裕充足可试切 ≤60fps",
    options: [
      [0, "不补帧"],
      [31, "≤30fps（推荐）"],
      [61, "≤60fps"],
      [999, "不限"],
    ],
  },
  {
    key: "maxFps1080p",
    label: "1080p",
    note: "1080p 下 780M 余裕较大，默认放行 ≤60fps（可把 60 帧 2× 补到 120 帧）",
    options: [
      [0, "不补帧"],
      [31, "≤30fps"],
      [61, "≤60fps（推荐·可补120）"],
      [999, "不限"],
    ],
  },
  {
    key: "maxFps720p",
    label: "720p 及以下",
    note: "低分辨率负载极轻，推荐放行 ≤60fps（2× 补到 120 帧）",
    options: [
      [0, "不补帧"],
      [31, "≤30fps"],
      [61, "≤60fps（推荐·可补120）"],
      [999, "不限"],
    ],
  },
];

interface AmfFrcSettingsPanelProps {
  defaultOn?: boolean;
}

export function AmfFrcSettingsPanel({ defaultOn }: AmfFrcSettingsPanelProps) {
  const [cfg, setCfg] = useState<AmfFrcConfig>(DEFAULT_AMF_CONFIG);
  const [expanded, setExpanded] = useState(true);
  const [saving, setSaving] = useState(false);
  const [savedTip, setSavedTip] = useState("");
  const [err, setErr] = useState("");

  useEffect(() => {
    let alive = true;
    invoke<AmfFrcConfig>("amf_frc_get_config")
      .then((res) => {
        if (alive && res) setCfg(res);
      })
      .catch((e) => {
        if (alive) setErr(String(e));
      });
    return () => {
      alive = false;
    };
  }, []);

  const saveConfig = async (next: AmfFrcConfig, tip = "已自动保存") => {
    const synced: AmfFrcConfig = {
      ...next,
      useAmfFrc: true,
      defaultOn: defaultOn ?? next.defaultOn,
    };
    setCfg(synced);
    setErr("");
    setSaving(true);
    try {
      const saved = await invoke<AmfFrcConfig>("amf_frc_set_config", { cfg: synced });
      setCfg(saved);
      setSavedTip(tip);
    } catch (e) {
      setErr(String(e));
    } finally {
      setSaving(false);
    }
  };

  return (
    <div
      style={{
        marginTop: 10,
        padding: "12px 14px",
        borderRadius: 10,
        border: "1px solid var(--line)",
        background: "rgba(255, 255, 255, 0.03)",
        display: "flex",
        flexDirection: "column",
        gap: 10,
      }}
    >
      <div
        style={{
          display: "flex",
          alignItems: "center",
          justifyContent: "space-between",
          gap: 10,
          flexWrap: "wrap",
        }}
      >
        <button
          type="button"
          className="sub-cred-btn on"
          onClick={() => setExpanded((v) => !v)}
          title="展开或收起 AMD 硬件补帧详细参数与分辨率帧率规则"
        >
          {expanded ? "AMD 硬件补帧高级参数与规则 ▾" : "AMD 硬件补帧高级参数与规则 ▸"}
        </button>
        <div style={{ display: "flex", alignItems: "center", gap: 8 }}>
          {saving ? (
            <span className="set-desc">保存中…</span>
          ) : savedTip ? (
            <span className="set-desc" style={{ color: "var(--text-strong)" }}>
              {savedTip}
            </span>
          ) : null}
          <button
            type="button"
            className="sub-cred-btn"
            onClick={() =>
              void saveConfig(
                { ...DEFAULT_AMF_CONFIG, defaultOn: defaultOn ?? cfg.defaultOn },
                "已恢复 780M 推荐设置",
              )
            }
          >
            恢复 780M 推荐默认
          </button>
        </div>
      </div>

      {!expanded ? (
        <span className="set-desc">
          当前配置：画质 {cfg.profile} · 搜索 {cfg.mvSearch} · 防帧混合{" "}
          {cfg.fallback ? "关" : "开"} · 4K≤{cfg.maxFps4k === 0 ? "禁" : cfg.maxFps4k >= 900 ? "不限" : `${cfg.maxFps4k - 1}fps`} · 1080p≤
          {cfg.maxFps1080p === 0 ? "禁" : cfg.maxFps1080p >= 900 ? "不限" : `${cfg.maxFps1080p - 1}fps`}
        </span>
      ) : (
        <>
          <div style={{ display: "flex", flexDirection: "column", gap: 4 }}>
            <div className="set-btn-row">
              <span className="set-k" style={{ flex: "none" }}>
                画质档位 (profile)
              </span>
              {PROFILE_OPTIONS.map(([val, label, tip]) => (
                <button
                  key={val}
                  type="button"
                  className={`sub-cred-btn${cfg.profile === val ? " on" : ""}`}
                  title={tip}
                  onClick={() => void saveConfig({ ...cfg, profile: val })}
                >
                  {label}
                </button>
              ))}
            </div>
            <span className="set-desc">
              控制 AMD 运动估计的精细度：档位越高动态过渡越干净但核显占用越高，8840U / 780M 推荐选「高 (high)」。
            </span>
          </div>

          <div style={{ display: "flex", flexDirection: "column", gap: 4 }}>
            <div className="set-btn-row">
              <span className="set-k" style={{ flex: "none" }}>
                运动搜索 (mv-search)
              </span>
              {MV_SEARCH_OPTIONS.map(([val, label, tip]) => (
                <button
                  key={val}
                  type="button"
                  className={`sub-cred-btn${cfg.mvSearch === val ? " on" : ""}`}
                  title={tip}
                  onClick={() => void saveConfig({ ...cfg, mvSearch: val })}
                >
                  {label}
                </button>
              ))}
            </div>
            <span className="set-desc">
              决定用完整分辨率还是降采样图像计算运动矢量：4K 24 帧如遇掉帧或同时开启 Anime4K 着色器，建议切到「性能降采样」。
            </span>
          </div>

          <div style={{ display: "flex", flexDirection: "column", gap: 4 }}>
            <div className="set-btn-row">
              <span className="set-k" style={{ flex: "none" }}>
                防帧混合 (fallback)
              </span>
              <button
                type="button"
                className={`sub-cred-btn${!cfg.fallback ? " on" : ""}`}
                onClick={() => void saveConfig({ ...cfg, fallback: false })}
              >
                开启防帧混合（推荐·fallback=no）
              </button>
              <button
                type="button"
                className={`sub-cred-btn${cfg.fallback ? " on" : ""}`}
                onClick={() => void saveConfig({ ...cfg, fallback: true })}
              >
                允许帧混合（fallback=yes）
              </button>
            </div>
            <span className="set-desc">
              对应 BlueskyFRC 的 Anti Frame Blend：开启后遇到剧烈切镜或置信度不足时直接重复上一帧，防止产生重影与果冻拖影。
            </span>
          </div>

          <div style={{ display: "flex", flexDirection: "column", gap: 4 }}>
            <div className="set-btn-row">
              <span className="set-k" style={{ flex: "none" }}>
                未来帧预读 (future-frame)
              </span>
              <button
                type="button"
                className={`sub-cred-btn${cfg.futureFrame ? " on" : ""}`}
                onClick={() => void saveConfig({ ...cfg, futureFrame: true })}
              >
                开启（更顺滑·推荐）
              </button>
              <button
                type="button"
                className={`sub-cred-btn${!cfg.futureFrame ? " on" : ""}`}
                onClick={() => void saveConfig({ ...cfg, futureFrame: false })}
              >
                关闭（最低延迟）
              </button>
            </div>
            <span className="set-desc">
              允许滤镜提前参考下一帧画面来计算中间帧，仅增加约 1 帧极微小的延迟，能明显提升镜头连续运动的顺滑度。
            </span>
          </div>

          <div style={{ display: "flex", flexDirection: "column", gap: 4 }}>
            <div className="set-btn-row">
              <span className="set-k" style={{ flex: "none" }}>
                驱动角标 (indicator)
              </span>
              <button
                type="button"
                className={`sub-cred-btn${!cfg.indicator ? " on" : ""}`}
                onClick={() => void saveConfig({ ...cfg, indicator: false })}
              >
                关闭（推荐）
              </button>
              <button
                type="button"
                className={`sub-cred-btn${cfg.indicator ? " on" : ""}`}
                onClick={() => void saveConfig({ ...cfg, indicator: true })}
              >
                开启（测试确认补帧用）
              </button>
            </div>
            <span className="set-desc">
              在画面角落显示 AMD AMF 官方补帧生效指示标志，平时看片建议关闭，仅在确认是否真正触发硬件补帧时开启。
            </span>
          </div>

          <div
            style={{
              marginTop: 4,
              paddingTop: 10,
              borderTop: "1px solid var(--line)",
              display: "flex",
              flexDirection: "column",
              gap: 8,
            }}
          >
            <div style={{ display: "flex", flexDirection: "column", gap: 2 }}>
              <span className="set-k" style={{ flex: "none" }}>
                按分辨率设置补帧帧率上限（超出自动跳过，保持原帧率播放）
              </span>
              <span className="set-desc">
                播放视频时自动检测分辨率档位与源帧率：在上限内才执行 2× 硬件补帧，超过上限（如 4K 60fps）则自动跳过，兼顾 4K 24→48、1080p 60→120 与核显性能边界。
              </span>
            </div>

            {RESOLUTION_RULES.map((rule) => (
              <div
                key={rule.key}
                style={{ display: "flex", flexDirection: "column", gap: 3, paddingLeft: 4 }}
              >
                <div className="set-btn-row">
                  <span className="set-k" style={{ flex: "none", minWidth: 175 }}>
                    {rule.label}
                  </span>
                  {rule.options.map(([limit, text]) => (
                    <button
                      key={limit}
                      type="button"
                      className={`sub-cred-btn${cfg[rule.key] === limit ? " on" : ""}`}
                      onClick={() => void saveConfig({ ...cfg, [rule.key]: limit })}
                    >
                      {text}
                    </button>
                  ))}
                </div>
                <span className="set-desc">{rule.note}</span>
              </div>
            ))}
          </div>
        </>
      )}

      {err ? (
        <span className="set-desc" style={{ color: "#ff7875" }}>
          {err}
        </span>
      ) : null}
    </div>
  );
}
