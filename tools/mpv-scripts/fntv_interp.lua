-- fntv_interp.lua
-- AniBox · MPV 插帧（AI 补帧）实时切换
-- ───────────────────────────────────────────────────────────────────────
-- 触发：uosc 控制栏按钮
--   cycle:auto_awesome:fntv_interp@fntv_interp:no/yes!?插帧
--   点击时 uosc 自动算出下一值（no↔yes）并把 set 消息回传给本脚本；
--   本脚本据此应用插帧，并用 script-message-to uosc set 回写高亮态
--   （yes=高亮、no=不高亮）—— 实现「开启即高亮」。
-- 实时生效，无需重启 MPV。
--
-- 引擎档位：amf_frc | builtin | rife | mvtools | svp
--   - amf_frc：AMD 显卡驱动级硬件补帧（2×，D3D11 原生链路，支持按分辨率×帧率规则自动放行/跳过）。
--   - builtin：MPV 自带 interpolation + video-sync=display-resample（运动补偿/去抖动）。
--     注意：插值必须 display-resample 才工作，高刷屏（倍数 >2.5×）会被守卫拦回 audio。
--   - rife：RIFE v4.6 AI 2× 补帧（VapourSynth ncnn Vulkan）——仅 720P 及以下源能实时，
--     1080P 起跟不上（看门狗自动降级 MVTools）；组件 %APPDATA%/com.anibox.app/ai-enhance。
--   - mvtools：MVTools 真实运动补偿补帧（廉价、全显卡），RIFE 跟不上实时时的降级目标。
-- [lc-1819] SVP 档移除（永不支持）；[lc-1820] RIFE 档回归；[lc-2004] nvidia 档删除
-- （实测与内核 Vulkan 冲突紫屏/黑屏，永不支持）；rife_dml 档删除（ONNX 会话初始化异常，
-- 实测死链，ncnn 已覆盖同功能）；quality_tier 运动平滑基线删除（高刷屏被守卫拦=摆设，
-- 且是档位语义纠缠的源头）。

local mp = require 'mp'
local opt = require 'mp.options'
local utils = require 'mp.utils'

local conf = {
    -- auto | amf_frc | builtin | rife | mvtools | svp
    engine = 'auto',
    -- [lc-2012] 内置平滑 tscale 档（照抄 mpv.config 三档，`n` 键同款循环）：
    --   oversample = 电影模式（去抖动·零模糊）
    --   sphinx     = 动漫模式（收紧线条不发糊）
    --   bicubic    = 极致丝滑（bicubic 默认稍糊，param1=-0.40 稍锐化压制黏糊感）
    -- 仅 engine=builtin 且 display-resample 放行时生效。
    tscale = 'sphinx',
    -- 启动即开启插帧（默认关）
    default_on = false,
}
opt.read_options(conf, 'fntv_interp')

-- AMD amf_frc 持久化配置（存放在 %APPDATA%\com.anibox.app\anibox-amf-frc.conf，非管理员可写且升级不覆盖）
local AMF_PERSIST_NAME = 'anibox-amf-frc.conf'
local APP_ID = 'com.anibox.app'
local amf_conf = {
    use_amf_frc = true,
    default_on = true,
    profile = 'high',       -- auto | low | high | super
    mv_search = 'native',   -- native | performance
    fallback = false,       -- false=防帧混合(重复上一帧) / true=允许帧混合
    future_frame = true,    -- true=预读下一帧(更顺滑) / false=低延迟
    indicator = false,      -- true=显示 AMD 驱动角标 / false=隐藏
    -- 各分辨率档位允许补帧的最大源帧率（0=不补帧，26=≤25fps，31=≤30fps，61=≤60fps，999=不限）
    max_fps_4k = 31,
    max_fps_2k = 31,
    max_fps_1080p = 61,
    max_fps_720p = 61,
}

local function expand_path(p)
    local ok, r = pcall(function() return mp.command_native({ 'expand-path', p }) end)
    return ok and r or p
end

local function amf_persist_paths()
    local out = {}
    local appdata = os.getenv('APPDATA')
    if appdata and appdata ~= '' then
        out[#out + 1] = appdata:gsub('\\', '/') .. '/' .. APP_ID .. '/' .. AMF_PERSIST_NAME
    end
    out[#out + 1] = expand_path('~~/' .. AMF_PERSIST_NAME)
    return out
end

local function file_mtime(path)
    if not utils.file_info then return 0 end
    local ok, info = pcall(utils.file_info, path)
    if ok and info and info.mtime then return tonumber(info.mtime) or 0 end
    return 0
end

local function read_text_file(path)
    if utils.read_file then
        local ok, data = pcall(utils.read_file, path)
        if ok and data ~= nil then return data end
    end
    local f = io.open(path, 'rb')
    if not f then return nil end
    local data = f:read('*a')
    f:close()
    return data
end

local function parse_bool(v, default_val)
    local s = tostring(v or ''):lower()
    if s == 'yes' or s == 'true' or s == '1' or s == 'on' then return true end
    if s == 'no' or s == 'false' or s == '0' or s == 'off' then return false end
    return default_val
end

local function load_amf_conf()
    local best_text, best_mtime = nil, -1
    for _, path in ipairs(amf_persist_paths()) do
        local text = read_text_file(path)
        if text ~= nil then
            local mt = file_mtime(path)
            if best_text == nil or mt > best_mtime then
                best_text = text
                best_mtime = mt
            end
        end
    end
    if not best_text then return false end
    for line in best_text:gmatch('[^\r\n]+') do
        local k, v = line:match('^%s*([%w_]+)%s*=%s*(.-)%s*$')
        if k and v then
            if k == 'use_amf_frc' then amf_conf.use_amf_frc = parse_bool(v, amf_conf.use_amf_frc)
            elseif k == 'default_on' then amf_conf.default_on = parse_bool(v, amf_conf.default_on)
            elseif k == 'profile' and (v == 'auto' or v == 'low' or v == 'high' or v == 'super') then
                amf_conf.profile = v
            elseif k == 'mv_search' and (v == 'native' or v == 'performance') then
                amf_conf.mv_search = v
            elseif k == 'fallback' then amf_conf.fallback = parse_bool(v, amf_conf.fallback)
            elseif k == 'future_frame' then amf_conf.future_frame = parse_bool(v, amf_conf.future_frame)
            elseif k == 'indicator' then amf_conf.indicator = parse_bool(v, amf_conf.indicator)
            elseif k == 'max_fps_4k' or k == 'max_fps_2k' or k == 'max_fps_1080p' or k == 'max_fps_720p' then
                local n = tonumber(v)
                if n ~= nil and n >= 0 then amf_conf[k] = n end
            end
        end
    end
    return true
end

local function save_amf_conf()
    local content = table.concat({
        '# AniBox AMD amf_frc 硬件补帧持久化配置（请勿手动删除，升级不覆盖）',
        'use_amf_frc=' .. (amf_conf.use_amf_frc and 'yes' or 'no'),
        'default_on=' .. (amf_conf.default_on and 'yes' or 'no'),
        'profile=' .. tostring(amf_conf.profile),
        'mv_search=' .. tostring(amf_conf.mv_search),
        'fallback=' .. (amf_conf.fallback and 'yes' or 'no'),
        'future_frame=' .. (amf_conf.future_frame and 'yes' or 'no'),
        'indicator=' .. (amf_conf.indicator and 'yes' or 'no'),
        'max_fps_4k=' .. tostring(amf_conf.max_fps_4k),
        'max_fps_2k=' .. tostring(amf_conf.max_fps_2k),
        'max_fps_1080p=' .. tostring(amf_conf.max_fps_1080p),
        'max_fps_720p=' .. tostring(amf_conf.max_fps_720p),
        '',
    }, '\n')
    for _, path in ipairs(amf_persist_paths()) do
        local ok = pcall(function()
            local f = io.open(path, 'wb')
            if not f then error('open failed') end
            f:write(content)
            f:close()
        end)
        if ok then return true end
    end
    return false
end

if load_amf_conf() then
    if amf_conf.use_amf_frc then
        conf.engine = 'amf_frc'
        conf.default_on = amf_conf.default_on
    end
elseif (conf.engine or ''):lower() == 'amf_frc' then
    amf_conf.use_amf_frc = true
    amf_conf.default_on = conf.default_on == true
end

-- uosc 外部属性名（须与 controls 行 @fntv_interp 的脚本名一致）
local EXT = 'fntv_interp'

-- 当前实际挂载的引擎（'amf_frc' | 'rife' | 'mvtools' | 'svp' | 'builtin' | nil）。
-- 看门狗据此决定降级目标（rife→mvtools→关闭；amf_frc→performance→关闭），与 conf.engine（用户选择）分开。
local active_engine = nil

-- [lc-2060] 插帧开关状态（原声明在文件后半段，为让上方 interp_status_text() 能读到，
-- 上移到此处；Lua 的 local 作用域从声明处开始，写在使用点之后会读到全局 nil）。
local interp_on = false
local amf_skip_reason = nil
local amf_session_mv_override = nil
local amf_applied_sig = nil
local amf_last_skip_toast_sig = nil
local amf_menu_anchor = nil
local refresh_amf_menu

local function skin_is_glass()
    local f = io.open(mp.find_config_file('script-opts/anibox_skin.conf') or '', 'r')
    if not f then return false end
    local glass = false
    for line in f:lines() do
        local v = line:match('^%s*skin%s*=%s*(%S+)')
        if v then glass = (v == 'glass' or v == 'clear') end
    end
    f:close()
    return glass
end

-- [lc-2060] 起播提示改由 fntv_status_stack 统一绘制（左上角胶囊栈的一行）。
-- 原来这里自己画一个胶囊（lc-2044 的深棕配色），现在四类状态（插帧/置顶/着色器/弹幕）
-- 要「从上往下依次排列」，必须由一个中央绘制方管坐标 —— 各画各的一定会叠在一起。
-- 本脚本只负责把「当前插帧状态」上报给它：
--   · set   = 常驻一行（起播后一直显示当前档位）
--   · flash = 临时提示（失败/降级等原因需要额外说明时）
-- ⚠️ 两者必须用**不同的 key**（`interp` 常驻 / `interp-msg` 临时）：
-- 同 key 会让临时提示顶掉常驻行，提示消失后连档位一起不见，
-- 而且 set/flash 都改同一行还会出现「两条一样的胶囊」（用户实测的双 UI 条）。
local STATUS_KEY = 'interp'
local FLASH_KEY = 'interp-msg'
local stack_set = function(text)
    mp.commandv('script-message-to', 'fntv_status_stack', 'set', STATUS_KEY, tostring(text or ''))
end
local stack_flash = function(text, ms)
    mp.commandv('script-message-to', 'fntv_status_stack', 'flash', FLASH_KEY,
        tostring(text or ''), tostring(ms or 2500))
end

-- [lc-2060] toast(...) 是**异常/失败说明**，不再承担"报告当前档位"的职责。
-- 档位由 publish_status() 写常驻行 —— 两者曾经的重复（同一句话先 flash 再 set）
-- 会在左上角出现**两条一样的胶囊**（用户实测"双 UI 条"）。
--
-- 所以：凡是「XX 已开启 / 已关闭」这种**状态复述**一律不走 toast（常驻行已经写着），
-- 只有「降级 / 失败 / 资源缺失 / 额外注意」这类**需要解释**的才 flash。
local function toast(msg)
    stack_flash((tostring(msg or ''):gsub('%s*\n%s*', ' ')), 3000)
end

-- 把当前引擎状态压成一行短文案（常驻行）。
-- ⚠️ interp_on 的 local 声明必须在**本函数之前**（Lua 的 local 作用域从声明处开始，
-- 写在后面会读成全局 nil → 状态行永远显示"已关闭"）。它的声明已上移到 active_engine 旁。
local function interp_status_text()
    if not interp_on then return '插帧 已关闭' end
    local e = active_engine
    if e == 'amf_frc' then
        local mv = amf_session_mv_override or amf_conf.mv_search or 'native'
        return string.format('插帧 AMD 2× (%s·%s)', tostring(amf_conf.profile), tostring(mv))
    end
    if (conf.engine or ''):lower() == 'amf_frc' and amf_skip_reason then
        return '插帧 AMD 已跳过（' .. tostring(amf_skip_reason) .. '）'
    end
    if e == 'svp' then return '插帧 SVP（按刷新率自适应）' end
    if e == 'mvtools' then return '插帧 MVTools 2×' end
    if e == 'rife' then return '插帧 RIFE 2×' end
    if e == 'builtin' then return '插帧 内置平滑' end
    return '插帧 已开启'
end

function publish_status()
    stack_set(interp_status_text())
    local badge
    if not interp_on then
        badge = '已关闭'
    elseif active_engine == 'amf_frc' then
        badge = 'AMD 2×'
    elseif (conf.engine or ''):lower() == 'amf_frc' and amf_skip_reason then
        badge = 'AMD 跳过'
    elseif active_engine then
        badge = tostring(active_engine)
    else
        badge = '待命'
    end
    pcall(function() mp.set_property_native('user-data/fntv_interp/badge', badge) end)
end

-- [lc-1833] 档位持久化：把 engine/default_on 回写 script-opts/fntv_interp.conf
-- （与设置面板 Rust ai_enhance_set_* 同文件同模板）。菜单改档 → 落盘；面板读同一文件
-- → 两边默认值永远一致。toggle 不持久（会话级开关，不碰 default_on）。
local function persist_conf()
    local is_amf = (tostring(conf.engine or ''):lower() == 'amf_frc')
    amf_conf.use_amf_frc = is_amf
    if is_amf then
        amf_conf.default_on = conf.default_on == true
    end
    save_amf_conf()
    pcall(function()
        local p = mp.command_native({ 'expand-path', '~~/script-opts/fntv_interp.conf' })
        local f = io.open(p, 'w')
        if not f then return end
        f:write('# AniBox 插帧配置（设置面板「AI 增强」与播放器菜单均写入）\n'
            .. 'engine=' .. tostring(conf.engine) .. '\n'
            .. 'tscale=' .. tostring(conf.tscale) .. '\n'
            .. 'default_on=' .. (conf.default_on and 'yes' or 'no') .. '\n')
        f:close()
    end)
end

-- 通知 uosc 更新按钮高亮态（yes=高亮 / no=不高亮）
local function set_uosc(val)
    pcall(function()
        mp.commandv('script-message-to', 'uosc', 'set', EXT, val)
    end)
end

-- [lc-1861] 高刷屏 display-resample 过载保护（音画不同步的真实根因之一）
-- ───────────────────────────────────────────────────────────────────────
-- 根因（实测日志）：160Hz 屏播 24fps 源时，display-resample 会把渲染抬到显示器帧率
-- （24→160fps 的 tscale 插值），GPU 跟不上 → 帧调度崩坏（日志里 "display FPS: 1152/
-- 5504/…" 乱跳）→ 紧接着 "Audio device underrun" + "Audio/Video desynchronisation
-- detected!"。这是「开启内置平滑/画质档基线后音画不同步」的直接来源，与 VapourSynth
-- 帧率翻倍无关（后者经实测在 video-sync=audio 下 avsync≈0，只丢帧不跑偏）。
-- 策略：显示器帧率 / 源帧率 倍数 ≤ 2.5（48/60/72Hz 播 24fps 等）才走 display-resample；
-- 超过则退回 video-sync=audio（不重采样、绝不拖音频），宁可少一层运动平滑也保同步。
local function display_resample_safe()
    local dfps = tonumber(mp.get_property('display-fps') or '0') or 0
    local sfps = tonumber(mp.get_property('container-fps') or '0') or 0
    if dfps <= 0 or sfps <= 0 then return true, dfps, sfps end -- 未知时保守沿用旧行为
    return (dfps / sfps) <= 2.5, dfps, sfps
end

-- 开启 display-resample（含音频安全项：保音高，限制视频钟漂移幅度）
-- [lc-2012] 按 conf.tscale 应用 mpv.config 三档：电影(oversample) / 动漫(sphinx+blur
-- 0.65) / 丝滑(bicubic+param1=-0.40)。参数值照抄 mpv.config 页面说明。
local function enable_display_resample()
    local t = tostring(conf.tscale or 'sphinx'):lower()
    mp.set_property('interpolation', 'yes')
    mp.set_property('video-sync', 'display-resample')
    if t == 'oversample' then
        mp.set_property('tscale', 'oversample')
    elseif t == 'bicubic' then
        mp.set_property('tscale', 'bicubic')
        pcall(function() mp.set_property('tscale-param1', '-0.40') end)
    else -- sphinx（默认/动漫）
        mp.set_property('tscale', 'sphinx')
        pcall(function() mp.set_property('tscale-blur', '0.65') end)
    end
    pcall(function() mp.set_property('audio-pitch-correction', 'yes') end)
    pcall(function() mp.set_property('video-sync-max-video-change', '1') end)
end

-- 内置平滑运动（MPV 自带，永远可用）
local function apply_builtin(on)
    if on then
        -- [lc-1853] 着色器互斥统一入口（所有调用方生效：菜单/档位基线/看门狗回退/起播）：
        -- display-resample 把渲染抬到显示器帧率（160Hz 屏每帧预算 6.25ms），Anime4K 全链
        -- 跑 160fps 必过载 → 卡顿 + display-resample 拖音频跑偏。着色器让路（用户口径：
        -- 动漫锐化优先），toast 说明。
        if (mp.get_property('glsl-shaders') or '') ~= '' then
            pcall(function() mp.commandv('script-message-to', 'fntv_shader', 'clear') end)
            toast('着色器已自动关闭（与内置平滑同开在高刷屏会过载卡顿）')
        end
        local safe, dfps, sfps = display_resample_safe()
        if safe then
            enable_display_resample()
        else
            -- 高刷屏倍数过大：display-resample 会把渲染抬到显示器帧率导致过载→音画不同步，
            -- 改用 audio 同步（画面按源帧率平滑跟随，绝不拖音频）。
            mp.set_property('interpolation', 'no')
            mp.set_property('video-sync', 'audio')
            toast(string.format(
                '显示器 %.0fHz / 源 %.0ffps 倍数过高，内置平滑会过载导致音画不同步\n已改用音频同步（画面不重采样，保持同步）',
                dfps, sfps))
        end
    else
        mp.set_property('interpolation', 'no')
        mp.set_property('video-sync', 'audio')
    end
end

-- 移除可能由 AI / AMD 引擎注入的视频滤镜（保留弹幕 lavfi 与动态裁切等其它滤镜）
local AMF_FMT_LABEL = 'fntv-amf-fmt'
local AMF_FRC_LABEL = 'fntv-amf-frc'

local function clear_amf()
    pcall(function() mp.commandv('vf', 'remove', '@' .. AMF_FRC_LABEL) end)
    pcall(function() mp.commandv('vf', 'remove', '@' .. AMF_FMT_LABEL) end)
end

local function clear_vapoursynth()
    for _, f in ipairs(mp.get_property_native('vf') or {}) do
        if f.name == 'vapoursynth' then
            pcall(function() mp.commandv('vf', 'remove', 'vapoursynth') end)
        end
    end
end

local function clear_ai()
    clear_amf()
    clear_vapoursynth()
    pcall(function() mp.set_property('video-sync', 'audio') end)
end

local NL = string.char(10)  -- [lc-1820] 多行 toast 用拼接（源码零反斜杠转义）

-- ── AMD amf_frc 硬件补帧：分辨率×帧率规则与 D3D11 滤镜挂载 ──────────────────
local function get_video_geometry()
    local vp = mp.get_property_native('video-params') or {}
    local w = tonumber(vp.w or vp.width or mp.get_property('width') or '0') or 0
    local h = tonumber(vp.h or vp.height or mp.get_property('height') or '0') or 0
    return w, h
end

local function get_source_fps()
    local fps = tonumber(mp.get_property('container-fps') or '0') or 0
    if fps <= 0 then
        local vp = mp.get_property_native('video-params') or {}
        fps = tonumber(vp.fps or '0') or 0
    end
    if fps <= 0 and active_engine ~= 'amf_frc' then
        fps = tonumber(mp.get_property('estimated-vf-fps') or '0') or 0
    end
    return fps
end

local function classify_resolution_tier(w, h)
    if w <= 0 or h <= 0 then return 'unknown', '未知' end
    if w > 2560 or h > 1440 then return '4k', '4K' end
    if w > 1920 or h > 1080 then return '2k', '2K' end
    if w > 1280 or h > 720 then return '1080p', '1080p' end
    return '720p', '≤720p'
end

local function amf_tier_limit(tier)
    if tier == '4k' then return tonumber(amf_conf.max_fps_4k) or 31
    elseif tier == '2k' then return tonumber(amf_conf.max_fps_2k) or 31
    elseif tier == '1080p' then return tonumber(amf_conf.max_fps_1080p) or 61
    elseif tier == '720p' then return tonumber(amf_conf.max_fps_720p) or 61
    end
    return 61
end

local function format_limit_label(limit)
    local n = tonumber(limit) or 0
    if n <= 0 then return '不补帧' end
    if n >= 900 then return '不限帧率' end
    if n == 26 then return '≤25fps' end
    if n == 31 then return '≤30fps' end
    if n == 61 then return '≤60fps' end
    return string.format('≤%dfps', math.floor(n))
end

local function build_amf_spec(override_mv_search)
    local mv = override_mv_search or amf_session_mv_override or amf_conf.mv_search or 'native'
    local spec = string.format(
        'amf_frc=profile=%s:mv-search=%s:fallback=%s:future-frame=%s:indicator=%s',
        tostring(amf_conf.profile or 'high'),
        tostring(mv),
        amf_conf.fallback and 'yes' or 'no',
        amf_conf.future_frame and 'yes' or 'no',
        amf_conf.indicator and 'yes' or 'no'
    )
    return spec, mv
end

local function has_amf_filter()
    for _, f in ipairs(mp.get_property_native('vf') or {}) do
        if f.label == AMF_FRC_LABEL or f.name == 'amf_frc' then
            return true
        end
    end
    return false
end

local function amf_rule_check(w, h, fps)
    local speed = tonumber(mp.get_property('speed') or '1') or 1
    if math.abs(speed - 1) > 0.001 then
        return false, '倍速播放'
    end
    local ctx = mp.get_property('current-gpu-context') or ''
    if ctx ~= '' and ctx ~= 'd3d11' and ctx ~= 'd3d11va' then
        return false, '渲染后端非 D3D11（' .. ctx .. '）'
    end
    local tier, tier_label = classify_resolution_tier(w, h)
    local limit = amf_tier_limit(tier)
    if limit <= 0 then
        return false, tier_label .. ' 已设为不补帧'
    end
    if fps > 0 and fps > limit then
        local cap = (limit == 26 and 25) or (limit == 31 and 30) or (limit == 61 and 60) or math.floor(limit)
        return false, string.format('%s %.0ffps 超过上限(%dfps)', tier_label, fps, cap)
    end
    return true, tier_label
end

local function compute_amf_sig(w, h, fps)
    local speed = tonumber(mp.get_property('speed') or '1') or 1
    local speed_1x = math.abs(speed - 1) <= 0.001 and '1' or '0'
    local tier = classify_resolution_tier(w, h)
    local limit = amf_tier_limit(tier)
    local spec = build_amf_spec()
    return string.format('%dx%d|%d|%s|%s|%s', w, h, math.floor((fps or 0) * 10 + 0.5), speed_1x, spec, tostring(limit))
end

local function apply_amf_frc(override_mv_search)
    clear_amf()
    local w, h = get_video_geometry()
    if w <= 0 or h <= 0 then
        return 'pending', '等待视频参数就绪'
    end
    local fps = get_source_fps()
    local ok, detail = amf_rule_check(w, h, fps)
    if not ok then
        return 'skipped', detail
    end
    local spec, mv = build_amf_spec(override_mv_search)
    pcall(function() mp.commandv('vf', 'pre', '@' .. AMF_FRC_LABEL .. ':' .. spec) end)
    pcall(function() mp.commandv('vf', 'pre', '@' .. AMF_FMT_LABEL .. ':format=d3d11') end)
    if not has_amf_filter() then
        clear_amf()
        return 'failed', 'amf_frc 滤镜挂载失败（需 D3D11 + AMD AMF 驱动支持）'
    end
    pcall(function() mp.set_property('video-sync', 'audio') end)
    pcall(function() mp.set_property('interpolation', 'no') end)
    mp.log('info', string.format(
        '[fntv_interp] AMD amf_frc 已启用 (%dx%d @ %.2ffps, %s, mv-search=%s, fallback=%s, future=%s)',
        w, h, fps, tostring(amf_conf.profile), tostring(mv),
        amf_conf.fallback and 'yes' or 'no', amf_conf.future_frame and 'yes' or 'no'))
    return 'ok', detail
end

-- ── [lc-1820] RIFE（AI 增强）组件自检 + 挂载 ─────────────────────────────
-- 与 Rust enhance.rs 的 REQUIRED_FILES 同口径；环境（VSSCRIPT_PATH/PATH）由
-- MpvSession::launch 在组件就绪时注入，这里只判文件与当前片源安全条件。
local RIFE_REQUIRED = {
    'vs/rife.vpy',
    'runtime/Lib/site-packages/vapoursynth/vsscript.dll',
    'runtime/libvapoursynth.dll',
    'runtime/plugins/librife.dll',
    'runtime/plugins/MiscFilters.dll',
    'runtime/models/rife-v4.6/flownet.bin',
    'runtime/models/rife-v4.6/flownet.param',
}
local function rife_ready()
    local appdata = os.getenv('APPDATA')
    if not appdata then return false end
    local root = appdata .. '/com.anibox.app/ai-enhance'
    for _, rel in ipairs(RIFE_REQUIRED) do
        local f = io.open(root .. '/' .. rel, 'rb')
        if not f then return false end
        f:close()
    end
    return true
end

-- 当前片源是否可安全挂 RIFE（安全契约简版，vpy 内还有一道硬红线）：
-- 倍速 / HDR(PQ/HLG) / 超过 4K 的源拒绝（ncnn Vulkan 实时性边界）。
local function rife_source_safe()
    local speed = tonumber(mp.get_property('speed') or '1') or 1
    if math.abs(speed - 1) > 0.001 then return false, '倍速播放' end
    local gamma = tostring(mp.get_property('video-params/gamma') or ''):lower()
    if gamma == 'pq' or gamma == 'hlg' then return false, 'HDR/HLG 片源' end
    local w = tonumber(mp.get_property('width') or '0') or 0
    local h = tonumber(mp.get_property('height') or '0') or 0
    if w > 3840 or h > 2160 then return false, '超过 4K 的片源' end
    return true
end

-- 挂 RIFE：vf 子选项路径含盘符冒号，值必须双引号包裹（mpv list 选项转义规则）。
local function apply_rife()
    local ok, why = rife_source_safe()
    if not ok then
        return false, '当前不适用（' .. why .. '）'
    end
    local appdata = os.getenv('APPDATA') or ''
    local vpy = appdata .. '/com.anibox.app/ai-enhance/vs/rife.vpy'
    local w = tonumber(mp.get_property('width') or '1280') or 1280
    local h = tonumber(mp.get_property('height') or '720') or 720
    -- user_data 9 字段（对齐 vpy）：gpu(-1) x max_w x max_h x threads(1) x matrix(0)
    -- x uhd(0) x pipeline(0) x out_w x out_h —— max 取源尺寸（空间质量红线：不降采样）
    local ud = table.concat({ -1, w, h, 1, 0, 0, 0, w, h }, 'x')
    local vf = string.format(
        'vapoursynth=file="%s":buffered-frames=4:concurrent-frames=1:user-data=%s',
        vpy, ud)
    local set_ok = pcall(function() mp.set_property('vf', vf) end)
    if not set_ok then return false, '滤镜挂载失败' end
    -- [lc-1852] video-sync 用 audio 而非 display-resample：RIFE 由 vf 直出 2× 帧
    -- （帧 pts 已翻倍），不需要 display-resample 对齐刷新率（那是给内置 tscale 用的）。
    -- 实测教训：display-resample 下视频时钟慢（1080p 推理 35ms/帧 > 20.8ms 预算）时
    -- **音频被拉伸迁就慢视频** → 全程音画脱节（用户实测「开 RIFE 直接音画不同步」）。
    -- audio 同步下视频慢就丢帧（偶尔卡一下），音频永远准——观感可接受且看门狗兜底回退。
    pcall(function() mp.set_property('video-sync', 'audio') end)
    pcall(function() mp.set_property('interpolation', 'no') end) -- RIFE 已是 2×，tscale 不再叠
    return true
end

-- [lc-2012][lc-2265] 挂 open-svpflow 档：video-sync=audio（绝不拖音频）。目标帧率由
-- vpy 内部按 display_fps 自适应取档（上限 165，60Hz 屏=60）——lua 侧无需感知。
-- user_data：level(0=hq/1=mq/2=lq) x fps（video_in 不带帧率，[lc-1862] 同款）。
-- buffered-frames=12：SVP 前后向取帧窗口大（实测 4 会报 "Frame N requested"）。
local function apply_svp()
    local ok, why = rife_source_safe()
    if not ok then
        return false, '当前不适用（' .. why .. '）'
    end
    local appdata = os.getenv('APPDATA') or ''
    local vpy = appdata .. '/com.anibox.app/ai-enhance/vs/open-svpflow.vpy'
    local fps = tonumber(mp.get_property('container-fps') or '0') or 0
    local ud = table.concat({ 1, string.format('%.6f', fps) }, 'x')
    local vf = string.format(
        'vapoursynth=file="%s":buffered-frames=12:concurrent-frames=1:user-data=%s',
        vpy, ud)
    local set_ok = pcall(function() mp.set_property('vf', vf) end)
    if not set_ok then return false, '滤镜挂载失败' end
    pcall(function() mp.set_property('video-sync', 'audio') end)
    pcall(function() mp.set_property('interpolation', 'no') end)
    return true
end

-- MVTools 真实运动补偿补帧（廉价兜底）：随包 mvtools.dll。
local MVTOOLS_REQUIRED = {
    'vs/mvtools.vpy',
    'runtime/plugins/mvtools.dll',
}
-- [lc-2012] open-svpflow 档（SVP 开源重写版，OpenCL GPU 加速；自适应取档组件 1.3.1 起）。
-- 实测 5070：720p 6.68× / 1080p 5.76× 实时（HQ 档）——性能最好的真实补帧引擎。
local SVP_REQUIRED = {
    'vs/open-svpflow.vpy',
    'runtime/plugins/svpflow1_vs.dll',
    'runtime/plugins/svpflow2_vs.dll',
}

local function files_ready(required)
    local appdata = os.getenv('APPDATA')
    if not appdata then return false end
    local root = appdata .. '/com.anibox.app/ai-enhance'
    for _, rel in ipairs(required) do
        local f = io.open(root .. '/' .. rel, 'rb')
        if not f then return false end
        f:close()
    end
    return true
end

local function mvtools_ready() return files_ready(MVTOOLS_REQUIRED) end
local function svp_ready() return files_ready(SVP_REQUIRED) end

-- 挂 MVTools 真实补帧：保持 video-sync=audio（绝不转 display-resample 拖音频）。
-- [lc-2004] 画质档位联动删除，vpy 固定跑 balanced 档（recovery/economy 从未验证过收益）。
local function apply_mvtools()
    local ok, why = rife_source_safe()
    if not ok then
        return false, '当前不适用（' .. why .. '）'
    end
    local appdata = os.getenv('APPDATA') or ''
    local vpy = appdata .. '/com.anibox.app/ai-enhance/vs/mvtools.vpy'
    -- [lc-1862] 源帧率必须经 user-data 传给 vpy：mpv 的 video_in 源不带帧率
    -- （video_in.fps_num=0），FlowFPS 必须先 AssumeFPS 才能工作，帧率只能由这里给。
    local fps = tonumber(mp.get_property('container-fps') or '0') or 0
    local ud = table.concat({ 1, -1, string.format('%.6f', fps) }, 'x')
    -- [lc-1862] concurrent-frames=4：mvtools 单帧图评估基本是单核，concurrent=1 时
    -- 1080p 只能跑 ~0.75× 实时（i5-14600KF 实测），看门狗会误判“跟不上”把补帧关掉；
    -- 提到 4 后多帧并行吃满多核（实测 1.25× 起，静态片源 1.6×+），稳定实时。
    -- buffered-frames=8 与 concurrent 相乘=32 帧窗口，足够 FlowFPS 的前后向取帧。
    local vf = string.format(
        'vapoursynth=file="%s":buffered-frames=8:concurrent-frames=4:user-data=%s',
        vpy, ud)
    local set_ok = pcall(function() mp.set_property('vf', vf) end)
    if not set_ok then return false, '滤镜挂载失败' end
    pcall(function() mp.set_property('video-sync', 'audio') end)
    pcall(function() mp.set_property('interpolation', 'no') end)
    return true
end

-- [lc-1834] RIFE 吞吐看门狗（实现在 interp_on 声明之后，此处前置声明供 apply 引用）：
-- RIFE 慢于实时（RTX5070 实测 1080p≈35ms/帧 > 20.8ms 预算）时视频管线越拖越远，
-- display-resample 又拖着音频跑偏（表现为「像加速的音画不同步」，底栏 vf 帧率掉回源帧率）。
local start_rife_watchdog, stop_rife_watchdog

-- 核心：按引擎应用/关闭插帧（含 OSD 提示）
local function apply(on)
    stop_rife_watchdog()
    -- [lc-1351] 手动占用广播：本脚本接管插帧链期间，fntv_aq.lua 的自适应平滑让路，
    -- 避免两套脚本交替覆写 interpolation/video-sync 互相打架。
    pcall(function() mp.commandv('script-message', 'fntv-interp-manual', on and 'yes' or 'no') end)
    if on then
        local eng = (conf.engine or 'auto'):lower()

        if eng == 'amf_frc' then
            clear_vapoursynth()
            local w, h = get_video_geometry()
            local fps = get_source_fps()
            local sig = (w > 0 and h > 0) and compute_amf_sig(w, h, fps) or nil
            local status, detail = apply_amf_frc()
            if status == 'ok' then
                amf_skip_reason = nil
                amf_applied_sig = sig
                amf_last_skip_toast_sig = nil
                active_engine = 'amf_frc'
                start_rife_watchdog()
            elseif status == 'skipped' then
                amf_skip_reason = detail
                amf_applied_sig = sig
                active_engine = nil
                pcall(function() mp.set_property('video-sync', 'audio') end)
                pcall(function() mp.set_property('interpolation', 'no') end)
                mp.log('info', '[fntv_interp] AMD amf_frc 已跳过（' .. tostring(detail) .. '）')
                if sig ~= amf_last_skip_toast_sig then
                    amf_last_skip_toast_sig = sig
                    toast('AMD 补帧已跳过：' .. tostring(detail))
                end
            elseif status == 'pending' then
                amf_skip_reason = nil
                active_engine = nil
            else
                amf_skip_reason = detail
                amf_applied_sig = sig
                apply_builtin(true)
                active_engine = 'builtin'
                toast('插帧：' .. tostring(detail) .. NL .. '已回退 MPV 内置平滑运动')
            end
            publish_status()
            return
        end

        clear_amf()
        amf_skip_reason = nil
        amf_applied_sig = nil

        -- [lc-2004] nvidia 档已删除：实测与内核 Vulkan 呈现上下文冲突（紫屏/黑屏），永不支持。
        -- [lc-2004] rife_dml 档已删除：ONNX 会话初始化异常（实测死链），ncnn 后端覆盖同功能。

        -- [lc-2012][lc-2265] svp：open-svpflow 自适应补帧（性能最好的真实补帧；跟不上回退 mvtools）
        if eng == 'svp' then
            if svp_ready() then
                local ok = apply_svp()
                if ok then
                    active_engine = 'svp'
                    start_rife_watchdog()
                    -- 状态由常驻行显示；这里只说明「跟不上会降级」这个常驻行装不下的信息
                    toast('SVP 跟不上实时会自动降级 MVTools（保持音画同步）')
                    publish_status()
                    return
                end
            end
            if mvtools_ready() then
                if apply_mvtools() then
                    active_engine = 'mvtools'
                    start_rife_watchdog()
                    toast('插帧：SVP 资源未就绪（需 1.3.1+ 组件），已回退 MVTools')
                    publish_status()
                    return
                end
            end
            apply_builtin(true)
            active_engine = 'builtin'
            toast('插帧：SVP 资源未就绪（更新 AI 增强组件到 1.3.1+）' .. NL .. '已回退 MPV 内置平滑运动')
            publish_status()
            return
        end

        if eng == 'mvtools' then
            if not mvtools_ready() then
                apply_builtin(true)
                active_engine = 'builtin'
                toast('插帧：MVTools 资源未就绪（缺 mvtools.dll）' .. NL .. '已回退 MPV 内置平滑运动')
                publish_status()
                return
            end
            local ok, why = apply_mvtools()
            if ok then
                active_engine = 'mvtools'
                start_rife_watchdog()
                -- [lc-1862] 生效自检：vf 设置成功但滤镜可能异步失败（vpy 报错会被 mpv
                -- 静默禁用整条 vapoursynth 滤镜，用户只看到帧率不变）。2.5s 后核对
                -- estimated-vf-fps 是否真的翻倍，否则明确 toast 报错（不再静默）。
                mp.add_timeout(2.5, function()
                    if active_engine ~= 'mvtools' then return end
                    local sfps = tonumber(mp.get_property('container-fps') or '0') or 0
                    local vfps = tonumber(mp.get_property('estimated-vf-fps') or '0') or 0
                    if sfps > 0 and vfps > 0 and vfps < sfps * 1.4 then
                        toast('插帧：MVTools 未生效（输出 ' .. string.format('%.2f', vfps)
                            .. 'fps ≈ 源帧率，非 2×）' .. NL
                            .. '请查看日志 vapoursynth 报错（mvtools.dll / vpy）')
                    end
                end)
            else
                apply_builtin(true)
                active_engine = 'builtin'
                toast('插帧：MVTools 挂载失败——' .. tostring(why) .. NL .. '已回退 MPV 内置平滑运动')
            end
            publish_status()
            return
        end

        if eng == 'rife' then
            -- RIFE v4.6 ncnn Vulkan（仅此一条后端；DirectML 后端已删——实测 ONNX 会话初始化异常）。
            -- 挂载失败再退 MVTools 真实补帧，最后才退内置平滑。
            if rife_ready() then
                local ok = apply_rife()
                if ok then
                    active_engine = 'rife'
                    start_rife_watchdog()
                    -- [lc-1856] 硬性要求前置告知：5070 实测 1080P 跟不上（自动降级保护）
                    -- 状态由常驻行显示；这条只留「适用上限」这一常驻行放不下的信息
                    toast('RIFE 仅 720P 及以下可实时（1080P 实测 5070 也跟不上，会自动降级）')
                    publish_status()
                    return
                end
            end
            if mvtools_ready() then
                local ok2 = apply_mvtools()
                if ok2 then
                    active_engine = 'mvtools'
                    start_rife_watchdog()
                    toast('插帧：RIFE 不可用，已回退 MVTools 60FPS')
                    publish_status()
                    return
                end
            end
            apply_builtin(true)
            active_engine = 'builtin'
            toast('插帧：AI 增强组件未就绪（设置 > AI 增强可下载）' .. NL .. '已回退 MPV 内置平滑运动')
            publish_status()
            return
        end

        if eng == 'builtin' then
            apply_builtin(true)
            active_engine = 'builtin'
            publish_status()
            return
        end

        -- auto 及其它：内置平滑
        apply_builtin(true)
        active_engine = 'builtin'
    else
        clear_ai()
        apply_builtin(false)
        active_engine = nil
        amf_skip_reason = nil
        amf_applied_sig = nil
        amf_last_skip_toast_sig = nil
    end
    -- [lc-2060] 无论走哪条分支，最后都把「当前插帧状态」同步到左上角状态栈的常驻行。
    publish_status()
end

-- 文件加载后：按默认开关设定初始「高亮态 + 插帧开关」
-- [lc-612] 同时同步内部开关状态 interp_on，供右键菜单 toggle 从正确状态起算
-- [lc-2060] interp_on 的 local 声明已上移到 active_engine 旁（状态行要读它）。

-- [lc-1834] RIFE 吞吐看门狗：健康时 estimated-vf-fps ≈ 2×源帧率；持续两个采样窗
-- （每窗 3s）都低于 1.6× 源帧率 ⇒ 推理慢于实时，自动回退 MPV 内置平滑运动并提示
-- （引擎档保持用户选择不回写；下次换 720p 及以下片源仍可用 RIFE——实测 720p 19ms/帧可实时）。
do
    local timer, misses, last_drop
    local function stop()
        if timer then
            if timer.kill then timer:kill() end
            timer = nil
        end
        misses = 0
        last_drop = nil
    end
    stop_rife_watchdog = stop

    start_rife_watchdog = function()
        stop()
        -- 首帧前 estimated-vf-fps 不可信（滤镜初始化 + 首批推理偏慢），给 4s 预热
        timer = mp.add_timeout(4.0, function()
            timer = mp.add_periodic_timer(3.0, function()
                if mp.get_property('pause') == 'yes' then return end
                local src_fps = tonumber(mp.get_property('container-fps') or '0') or 0
                -- [lc-1853] 判据重写：VO 丢帧差分是唯一可靠信号。estimated-vf-fps 读的是
                -- 输出帧 pts 差——RIFE 的 AssumeFPS(2x) 让它**恒等于标称 48fps**，推理再慢
                -- 也不变（实测 headless 与真机双确认），上一版判据永不命中就是这个原因。
                -- frame-drop-count（VO 端丢帧）在 audio 同步下随推理不足线性上涨，才反映真实。
                local drop = tonumber(mp.get_property('frame-drop-count') or '0') or 0
                local ddrop = drop - (last_drop or 0)
                last_drop = drop
                -- 3s 窗口内 VO 丢帧 > 源帧率×1.5（过半显示时刻无帧可显）⇒ 跟不上
                local overloaded = src_fps > 0 and ddrop > src_fps * 1.5
                if overloaded then
                    misses = (misses or 0) + 1
                    if misses >= 2 then
                        stop()
                        if interp_on then
                            local cur = active_engine
                            if cur == 'amf_frc' then
                                local cur_mv = amf_session_mv_override or amf_conf.mv_search or 'native'
                                if cur_mv ~= 'performance' then
                                    amf_session_mv_override = 'performance'
                                    amf_applied_sig = nil
                                    apply(true)
                                    toast('AMD 补帧负载过高，已临时切换为性能搜索模式（mv-search=performance）')
                                else
                                    clear_amf()
                                    apply_builtin(false)
                                    active_engine = nil
                                    amf_skip_reason = '实时性能不足'
                                    interp_on = false
                                    set_uosc('no')
                                    publish_status()
                                    toast('AMD 补帧仍跟不上实时（3 秒丢 ' .. tostring(ddrop)
                                        .. ' 帧），已关闭补帧（保持音画同步）')
                                end
                            elseif cur == 'rife' or cur == 'svp' then
                                -- RIFE 跟不上 → MVTools 真实补帧（保持 video-sync=audio）
                                if mvtools_ready() and apply_mvtools() then
                                    active_engine = 'mvtools'
                                    start_rife_watchdog() -- 继续监控 MVTools，仍不行再关
                                    set_uosc('yes')
                                    publish_status()
                                    toast('RIFE 慢于实时（3 秒丢 ' .. tostring(ddrop)
                                        .. ' 帧），已降级 MVTools 60FPS')
                                else
                                    clear_ai()
                                    apply_builtin(false)
                                    active_engine = nil
                                    interp_on = false
                                    set_uosc('no')
                                    publish_status()
                                    toast('RIFE 慢于实时且 MVTools 不可用，已关闭补帧（保持音画同步）')
                                end
                            elseif cur == 'mvtools' then
                                -- MVTools 仍跟不上 → 关闭补帧（绝不转 display-resample 拖音频）
                                clear_ai()
                                apply_builtin(false)
                                active_engine = nil
                                interp_on = false
                                set_uosc('no')
                                publish_status()
                                toast('MVTools 仍跟不上实时（3 秒丢 ' .. tostring(ddrop)
                                    .. ' 帧），已关闭补帧（保持音画同步）')
                            end
                        end
                    end
                else
                    misses = 0
                end
            end)
        end)
    end
end
-- [lc-2004] 画质档位基线（apply_quality_tier_baseline）已删除：quality_tier 与插帧解耦。
-- 运动平滑是否开启只由两个入口决定——插帧按钮/菜单（手动）与 default_on（自动）。

mp.register_event('file-loaded', function()
    amf_session_mv_override = nil
    amf_applied_sig = nil
    amf_last_skip_toast_sig = nil
    amf_skip_reason = nil
    local init = conf.default_on and 'yes' or 'no'
    interp_on = (init == 'yes')
    set_uosc(init)
    apply(interp_on)
end)

-- 监听 video-params / container-fps，在 amf_frc 模式下按分辨率×帧率规则延迟/动态评估
local function reevaluate_amf_if_needed()
    if not interp_on then return end
    if (conf.engine or ''):lower() ~= 'amf_frc' then return end
    local w, h = get_video_geometry()
    if w <= 0 or h <= 0 then return end
    local fps = get_source_fps()
    local sig = compute_amf_sig(w, h, fps)
    if sig == amf_applied_sig then return end
    apply(true)
end

mp.observe_property('video-params', 'native', reevaluate_amf_if_needed)
mp.observe_property('container-fps', 'number', reevaluate_amf_if_needed)

-- 监听 uosc 控制栏按钮（cycle:...@fntv_interp）点击：
-- uosc 算出下一值后回传 set 消息，本脚本据此应用插帧并回写高亮态。
mp.register_script_message('set', function(prop, value)
    if prop ~= EXT then return end
    local on = (value == 'yes' or value == true)
    interp_on = on
    amf_applied_sig = nil
    apply(on)
    set_uosc(value) -- 回写，确保 uosc 显示态与真实状态一致
end)

-- [lc-612] 右键菜单「插帧开关」切换入口（input.conf #menu: 项调用）：
-- 点击即翻转内部开关状态（不再依赖 uosc cycle 按钮）。
mp.register_script_message('toggle', function()
    interp_on = not interp_on
    amf_applied_sig = nil
    apply(interp_on)
    set_uosc(interp_on and 'yes' or 'no')
end)

-- [lc-1826] 播放器菜单实时切档；[lc-1833] 档位选择同时回写 conf（成为新的持久默认，
-- 与设置面板双向同步——面板读的就是同一份 fntv_interp.conf）：
--   fntv-interp-engine amf_frc|builtin|rife|mvtools|svp  → 切插帧引擎并立即开启
mp.register_script_message('fntv-interp-engine', function(v)
    local e = tostring(v or 'auto'):lower()
    if e ~= 'amf_frc' and e ~= 'builtin' and e ~= 'rife' and e ~= 'mvtools' and e ~= 'svp' then return end
    conf.engine = e
    interp_on = true
    amf_applied_sig = nil
    persist_conf()
    apply(true)
    set_uosc('yes')
    if refresh_amf_menu then refresh_amf_menu() end
end)

-- [lc-2012] 内置平滑三档（照抄 mpv.config 的 n 键循环：电影→动漫→丝滑）。
-- 仅 engine=builtin 时有意义；即时生效并持久化，下次起播同档。
local TSCALE_LABEL = {
    oversample = '电影模式（去抖动·零模糊）',
    sphinx = '动漫模式（sphinx·收紧线条不发糊）',
    bicubic = '极致丝滑（bicubic·参数锐化）',
}
mp.register_script_message('fntv-interp-tscale', function(v)
    local t = tostring(v or ''):lower()
    if t ~= 'oversample' and t ~= 'sphinx' and t ~= 'bicubic' then return end
    conf.tscale = t
    persist_conf()
    if interp_on then
        local eng = (conf.engine or 'auto'):lower()
        if eng == 'builtin' or eng == 'auto' then
            apply(true) -- 重走 apply_builtin 应用新档
        end
    end
    toast('内置平滑：' .. (TSCALE_LABEL[t] or t) .. '（已存为默认）')
end)
-- [lc-1838] 画面预设用：静默复位插帧手动态（不带 apply 的关提示）。
-- [lc-2015] 画面预设编排已移除，本脚本只负责插帧自身开关/引擎。
mp.register_script_message('fntv-interp-off', function()
    pcall(function() mp.commandv('script-message', 'fntv-interp-manual', 'no') end)
    clear_ai()
    apply_builtin(false)
    active_engine = nil
    interp_on = false
    amf_skip_reason = nil
    amf_applied_sig = nil
    set_uosc('no')
    publish_status()
end)

-- ── AMD amf_frc 交互菜单与参数控制 ──────────────────────────────────────────
local AMF_PROFILE_LABEL = {
    auto = '自动 (auto)',
    low = '低 (low)',
    high = '高 (high·推荐)',
    super = '超高 (super)',
}

local function amf_status_summary()
    local w, h = get_video_geometry()
    local fps = get_source_fps()
    local vfps = tonumber(mp.get_property('estimated-vf-fps') or '0') or 0
    local tier, tier_label = classify_resolution_tier(w, h)
    local limit = amf_tier_limit(tier)
    local state_str
    if not interp_on then
        state_str = '已关闭'
    elseif active_engine == 'amf_frc' then
        state_str = string.format('运行中 (%.1ffps → %.1ffps)', fps, vfps > 0 and vfps or fps * 2)
    elseif amf_skip_reason then
        state_str = '已跳过（' .. tostring(amf_skip_reason) .. '）'
    else
        state_str = '待命中（' .. tostring(conf.engine) .. '）'
    end
    local geo_str = (w > 0 and h > 0) and string.format('%d×%d (%s · %.2ffps)', w, h, tier_label, fps) or '未加载视频'
    return string.format('片源: %s | 规则上限: %s | 状态: %s', geo_str, format_limit_label(limit), state_str)
end

local function build_amf_menu_data(anchor_name)
    local RADIO_ON, RADIO_OFF = 'radio_button_checked', 'radio_button_unchecked'
    local ON_ICON, OFF_ICON = 'toggle_on', 'toggle_off'
    local function radio(title, cmd, active, hint)
        return {
            title = title,
            hint = hint,
            icon = active and RADIO_ON or RADIO_OFF,
            selected = active == true,
            active = active == true,
            keep_open = true,
            value = cmd,
        }
    end
    local function toggle_row(title, cmd, on, hint)
        return {
            title = title,
            hint = hint or (on and '开启' or '关闭'),
            icon = on and ON_ICON or OFF_ICON,
            selected = on == true,
            active = on == true,
            keep_open = true,
            value = cmd,
        }
    end
    local function limit_menu(title, key, cur, opts, sep)
        local sub = {}
        for _, o in ipairs(opts) do
            sub[#sub + 1] = radio(o[1], { 'script-message', 'fntv-amf-set', key, tostring(o[2]), 'menu' }, cur == o[2], o[3])
        end
        return {
            title = title,
            hint = format_limit_label(cur),
            separator = sep == true,
            items = sub,
        }
    end

    local is_amf_engine = (conf.engine or ''):lower() == 'amf_frc'
    local items = {
        {
            title = amf_status_summary(),
            icon = 'info',
            keep_open = true,
            value = { 'script-message', 'fntv-amf-status' },
        },
        toggle_row(
            'AMD 硬件补帧总开关',
            is_amf_engine and { 'script-message', 'fntv-amf-toggle', 'master', 'menu' }
                or { 'script-message', 'fntv-interp-engine', 'amf_frc' },
            interp_on and is_amf_engine,
            (interp_on and is_amf_engine) and '已开启' or (is_amf_engine and '已关闭' or ('当前引擎: ' .. tostring(conf.engine)))
        ),
        toggle_row(
            '起播自动开启补帧',
            { 'script-message', 'fntv-amf-toggle', 'default_on', 'menu' },
            amf_conf.default_on,
            amf_conf.default_on and '默认开启' or '默认关闭'
        ),
        {
            title = '画质档位 (profile)',
            hint = AMF_PROFILE_LABEL[amf_conf.profile] or amf_conf.profile,
            separator = true,
            items = {
                radio('自动 (auto)', { 'script-message', 'fntv-amf-set', 'profile', 'auto', 'menu' }, amf_conf.profile == 'auto', '≤1440p 用 high，以上用 super'),
                radio('低 (low)', { 'script-message', 'fntv-amf-set', 'profile', 'low', 'menu' }, amf_conf.profile == 'low', '最少搜索层级·省核显'),
                radio('高 (high·推荐)', { 'script-message', 'fntv-amf-set', 'profile', 'high', 'menu' }, amf_conf.profile == 'high', '780M 核显均衡推荐'),
                radio('超高 (super)', { 'script-message', 'fntv-amf-set', 'profile', 'super', 'menu' }, amf_conf.profile == 'super', '最多搜索层级·高负载'),
            },
        },
        {
            title = '运动搜索模式 (mv-search)',
            hint = amf_conf.mv_search == 'native' and '原分辨率 (native)' or '性能降采样 (performance)',
            items = {
                radio('原分辨率搜索 (native·推荐)', { 'script-message', 'fntv-amf-set', 'mv_search', 'native', 'menu' }, amf_conf.mv_search == 'native', '画质最好'),
                radio('性能模式搜索 (performance)', { 'script-message', 'fntv-amf-set', 'mv_search', 'performance', 'menu' }, amf_conf.mv_search == 'performance', '降采样搜索·省核显功耗'),
            },
        },
        toggle_row(
            '防帧混合模式 (Anti Frame Blend)',
            { 'script-message', 'fntv-amf-toggle', 'fallback', 'menu' },
            not amf_conf.fallback,
            amf_conf.fallback and '关 (fallback=yes·允许混合)' or '开 (fallback=no·防鬼影)'
        ),
        toggle_row(
            '未来帧预读 (future-frame)',
            { 'script-message', 'fntv-amf-toggle', 'future_frame', 'menu' },
            amf_conf.future_frame,
            amf_conf.future_frame and '开 (更顺滑·+1帧延迟)' or '关 (低延迟)'
        ),
        toggle_row(
            'AMD 驱动状态角标 (indicator)',
            { 'script-message', 'fntv-amf-toggle', 'indicator', 'menu' },
            amf_conf.indicator,
            amf_conf.indicator and '开 (调试角标)' or '关'
        ),
        limit_menu('4K (>1440p) 补帧规则', 'max_fps_4k', amf_conf.max_fps_4k, {
            { '不补帧', 0, '4K 全部跳过' },
            { '仅 ≤25fps', 26, '放行 24p/25p' },
            { '≤30fps（推荐）', 31, '4K 24/30→48/60，60fps 跳过' },
            { '≤60fps', 61, '4K60→120（核显高负载）' },
            { '不限帧率', 999, '全部放行' },
        }, true),
        limit_menu('2K (1440p) 补帧规则', 'max_fps_2k', amf_conf.max_fps_2k, {
            { '不补帧', 0, '2K 全部跳过' },
            { '≤30fps（推荐）', 31, '2K 24/30→48/60' },
            { '≤60fps', 61, '2K60→120' },
            { '不限帧率', 999, '全部放行' },
        }),
        limit_menu('1080p 补帧规则', 'max_fps_1080p', amf_conf.max_fps_1080p, {
            { '不补帧', 0, '1080p 全部跳过' },
            { '≤30fps', 31, '仅补 24/30fps' },
            { '≤60fps（推荐·可补120）', 61, '1080p 60→120fps' },
            { '不限帧率', 999, '全部放行' },
        }),
        limit_menu('720p 及以下补帧规则', 'max_fps_720p', amf_conf.max_fps_720p, {
            { '不补帧', 0, '720p 全部跳过' },
            { '≤30fps', 31, '仅补 24/30fps' },
            { '≤60fps（推荐·可补120）', 61, '720p 60→120fps' },
            { '不限帧率', 999, '全部放行' },
        }),
    }

    local data = {
        type = 'fntv_amf_menu',
        title = 'AMD 硬件补帧设置 (amf_frc)',
        items = items,
    }
    if type(anchor_name) == 'string' and anchor_name ~= '' then
        data.anchor = anchor_name
    end
    return data
end

refresh_amf_menu = function()
    if skin_is_glass() then
        pcall(function()
            mp.commandv('script-message-to', 'modernz', 'update-menu-json', utils.format_json(build_amf_menu_data(amf_menu_anchor)))
        end)
        return
    end
    pcall(function()
        mp.commandv('script-message-to', 'uosc', 'update-menu', utils.format_json(build_amf_menu_data(amf_menu_anchor)))
    end)
end

local function open_amf_menu(anchor)
    amf_menu_anchor = (type(anchor) == 'string' and anchor ~= '') and anchor or nil
    if skin_is_glass() then
        pcall(function() mp.commandv('script-message-to', 'modernz', 'osc-show') end)
        local ok = pcall(function()
            mp.commandv('script-message-to', 'modernz', 'open-menu-json', utils.format_json(build_amf_menu_data(amf_menu_anchor)))
        end)
        if not ok then
            toast(amf_status_summary())
        end
        return
    end
    local ok = pcall(function()
        mp.commandv('script-message-to', 'uosc', 'open-menu', utils.format_json(build_amf_menu_data(amf_menu_anchor)))
    end)
    if not ok then
        toast(amf_status_summary())
    end
end

local function apply_amf_setting_change(msg_text, src)
    amf_session_mv_override = nil
    amf_applied_sig = nil
    amf_last_skip_toast_sig = nil
    save_amf_conf()
    if interp_on and (conf.engine or ''):lower() == 'amf_frc' then
        apply(true)
    else
        publish_status()
    end
    if msg_text then toast(msg_text) end
    if src == 'menu' then refresh_amf_menu() end
end

mp.register_script_message('fntv-amf-set', function(key, val, src)
    key = tostring(key or '')
    val = tostring(val or '')
    if key == 'profile' then
        if val ~= 'auto' and val ~= 'low' and val ~= 'high' and val ~= 'super' then return end
        amf_conf.profile = val
        apply_amf_setting_change('AMD 补帧画质档位：' .. (AMF_PROFILE_LABEL[val] or val), src)
    elseif key == 'mv_search' then
        if val ~= 'native' and val ~= 'performance' then return end
        amf_conf.mv_search = val
        apply_amf_setting_change('AMD 运动搜索：' .. (val == 'native' and '原分辨率 (native)' or '性能模式 (performance)'), src)
    elseif key == 'fallback' then
        amf_conf.fallback = parse_bool(val, amf_conf.fallback)
        apply_amf_setting_change('AMD 防帧混合：' .. (amf_conf.fallback and '关闭（允许帧混合）' or '开启（防鬼影）'), src)
    elseif key == 'future_frame' then
        amf_conf.future_frame = parse_bool(val, amf_conf.future_frame)
        apply_amf_setting_change('AMD 未来帧预读：' .. (amf_conf.future_frame and '开启' or '关闭（低延迟）'), src)
    elseif key == 'indicator' then
        amf_conf.indicator = parse_bool(val, amf_conf.indicator)
        apply_amf_setting_change('AMD 状态角标：' .. (amf_conf.indicator and '开启' or '关闭'), src)
    elseif key == 'default_on' then
        amf_conf.default_on = parse_bool(val, amf_conf.default_on)
        if (conf.engine or ''):lower() == 'amf_frc' then
            conf.default_on = amf_conf.default_on
            persist_conf()
        end
        apply_amf_setting_change('起播自动补帧：' .. (amf_conf.default_on and '开启' or '关闭'), src)
    elseif key == 'max_fps_4k' or key == 'max_fps_2k' or key == 'max_fps_1080p' or key == 'max_fps_720p' then
        local n = tonumber(val)
        if not n or n < 0 then return end
        amf_conf[key] = n
        local tier_name = (key == 'max_fps_4k' and '4K')
            or (key == 'max_fps_2k' and '2K')
            or (key == 'max_fps_1080p' and '1080p')
            or '720p及以下'
        apply_amf_setting_change(tier_name .. ' 补帧上限：' .. format_limit_label(n), src)
    end
end)

mp.register_script_message('fntv-amf-toggle', function(key, src)
    key = tostring(key or '')
    if key == 'master' then
        interp_on = not interp_on
        amf_applied_sig = nil
        apply(interp_on)
        set_uosc(interp_on and 'yes' or 'no')
        if src == 'menu' then refresh_amf_menu() end
        return
    elseif key == 'fallback' then
        amf_conf.fallback = not amf_conf.fallback
        apply_amf_setting_change('AMD 防帧混合：' .. (amf_conf.fallback and '关闭（允许帧混合）' or '开启（防鬼影）'), src)
    elseif key == 'future_frame' then
        amf_conf.future_frame = not amf_conf.future_frame
        apply_amf_setting_change('AMD 未来帧预读：' .. (amf_conf.future_frame and '开启' or '关闭（低延迟）'), src)
    elseif key == 'indicator' then
        amf_conf.indicator = not amf_conf.indicator
        apply_amf_setting_change('AMD 状态角标：' .. (amf_conf.indicator and '开启' or '关闭'), src)
    elseif key == 'default_on' then
        amf_conf.default_on = not amf_conf.default_on
        if (conf.engine or ''):lower() == 'amf_frc' then
            conf.default_on = amf_conf.default_on
            persist_conf()
        end
        apply_amf_setting_change('起播自动补帧：' .. (amf_conf.default_on and '开启' or '关闭'), src)
    end
end)

mp.register_script_message('fntv-amf-status', function()
    toast(amf_status_summary())
end)

mp.register_script_message('fntv-amf-menu', function(anchor)
    open_amf_menu(anchor)
end)

mp.register_script_message('fntv-amf-reload', function()
    local prev_use = amf_conf.use_amf_frc
    if load_amf_conf() then
        if amf_conf.use_amf_frc then
            conf.engine = 'amf_frc'
            conf.default_on = amf_conf.default_on
            interp_on = true
        elseif prev_use and (conf.engine or ''):lower() == 'amf_frc' then
            conf.engine = 'auto'
        end
    end
    amf_session_mv_override = nil
    amf_applied_sig = nil
    amf_last_skip_toast_sig = nil
    if interp_on and (conf.engine or ''):lower() == 'amf_frc' then
        set_uosc('yes')
        apply(true)
    else
        publish_status()
    end
end)

-- [lc-1895] 倍速守卫：mpv 的 display-resample 假定 1x 播放 —— 改 speed 会让视频钟与显示器
-- 时钟失配，**音画必然不同步**（用户实测「什么都不开，只开个倍速就不同步」）。倍速期间强制
-- 音频同步（画面按源帧率跟随、丢帧保同步），回到 1x 再按当前引擎/档位基线恢复。
local speed_guarded = false
mp.observe_property('speed', 'number', function(_, v)
    local spd = tonumber(v) or 1
    local off = math.abs(spd - 1) > 1e-3
    if off and not speed_guarded then
        speed_guarded = true
        if active_engine == 'amf_frc' then
            clear_amf()
            active_engine = nil
            amf_skip_reason = '倍速播放'
            publish_status()
        end
        pcall(function() mp.set_property('interpolation', 'no') end)
        pcall(function() mp.set_property('video-sync', 'audio') end)
        mp.log('info', ('[fntv_interp] 倍速 %.2fx → 强制 audio 同步（display-resample 不兼容倍速）'):format(spd))
    elseif (not off) and speed_guarded then
        speed_guarded = false
        amf_applied_sig = nil
        pcall(function()
            if interp_on then apply(true) end
        end)
        mp.log('info', '[fntv_interp] 回到 1x → 恢复插帧')
    end
end)

mp.log('info', '[fntv_interp] 已加载 (engine=' .. tostring(conf.engine) .. ', default_on=' .. tostring(conf.default_on) .. ')')

-- [lc-2342] ResumePrime —— 长时间暂停后恢复时，先 seek 回原位置把推理图「预热」再放。
--
-- 思路借自 Tigerest-Theater 的 InterpolationPolicy::ResumePrime（我们重写为 Lua）：
-- TRT/ncnn 一类的推理图闲置几秒后，第一次喂帧会明显偏慢，实测表现是恢复播放瞬间
-- 视频落后 70~150ms、连丢 10~25 帧（用户看到「暂停久了点播放，画面卡一下」）。
-- 做法：暂停 → 保持暂停的前提下 seek 回当前位置 → 等首帧真正渲染出来 → 再放。
-- 这样那几帧慢推理发生在暂停期间，用户只感觉到「点播放后画面已经在动了」。
--
-- 三条边界，缺一条就会变成新 bug：
--   ① 只在**我们自己的引擎**（rife/mvtools）挂载时做：内置平滑没有推理图，纯属白等；
--   ② 空闲阈值 5s（低于这个时长图还在缓存里，prime 反而更慢）；
--   ③ 有超时（3s）：seek 失败/片源不支持时不能把用户永远卡在暂停里 —— 到点无条件放行。
-- 另外，prime 期间的暂停必须与用户手动暂停区分开：本脚本自己置的 pause 不能被当成
-- 「用户想暂停」，否则下一次恢复会读到我们自己写的值（这是一个很隐蔽的自锁）。
local PRIME_IDLE = 5.0      -- 空闲多少秒后恢复才值得 prime
local PRIME_TIMEOUT = 3.0   -- prime 最长等多久，超时无条件放行
prime_paused_at = nil       -- 用户最后一次按暂停的时刻（nil = 当前不在暂停）
prime_in_flight = false     -- 我们自己正在 prime（此时 pause 变化不算用户操作）
prime_token = 0             -- 递增令牌：超时回调发现令牌变了就放弃（seek/切集会重置）

local function prime_eligible()
    -- 内置平滑没有推理图；未开插帧同样无需 prime
    return interp_on and (active_engine == 'rife' or active_engine == 'mvtools')
end

mp.observe_property('pause', 'bool', function(_, paused)
    if prime_in_flight then return end  -- 我们自己置的 pause，不参与计时
    if paused then
        prime_paused_at = mp.get_time()
    else
        local since = prime_paused_at
        prime_paused_at = nil
        if not since then return end
        local idle = mp.get_time() - since
        if idle < PRIME_IDLE or not prime_eligible() then return end
        -- 只有在真的还在播（有文件、有位置）时才 prime
        if mp.get_property_number('duration') == nil then return end
        local pos = mp.get_property_number('time-pos')
        if not pos then return end
        prime_in_flight = true
        prime_token = prime_token + 1
        local token = prime_token
        local released = false
        local function release(why)
            if released then return end
            released = true
            if token ~= prime_token then return end
            prime_in_flight = false
            pcall(function() mp.set_property_bool('pause', false) end)
            mp.log('info', ('[fntv_interp] 恢复预热结束（%s，空闲 %.1fs）'):format(why, idle))
        end
        -- 先重新暂停（用户刚点了播放，这里立刻接住），再 seek 到原位把推理图填满
        pcall(function() mp.set_property_bool('pause', true) end)
        pcall(function() mp.commandv('seek', pos, 'absolute', 'exact') end)
        -- 首帧渲染出来 = vo-passes 里任意 pass 的 count 增长了
        local base = 0
        pcall(function()
            for _, p in ipairs((mp.get_property_native('vo-passes') or {}).fresh or {}) do
                base = base + (p.count or 0)
            end
        end)
        local waited = 0
        local poll
        poll = mp.add_periodic_timer(0.05, function()
            waited = waited + 0.05
            local now = 0
            pcall(function()
                for _, p in ipairs((mp.get_property_native('vo-passes') or {}).fresh or {}) do
                    now = now + (p.count or 0)
                end
            end)
            if now > base then
                poll:kill()
                -- 首帧到了：再等一帧的余量，让图里填进不止一帧
                mp.add_timeout(0.12, function() release('首帧就绪') end)
            elseif waited >= PRIME_TIMEOUT then
                poll:kill()
                release('超时放行')
            end
        end)
        mp.log('info', ('[fntv_interp] 空闲 %.1fs 后恢复 → 预热推理图（%.2fs）'):format(idle, pos))
    end
end)

-- seek / 换文件时取消在途的 prime：否则令牌失效后 pause 会永久停在 true
mp.register_event('seek', function()
    if prime_in_flight then
        prime_token = prime_token + 1
        prime_in_flight = false
        pcall(function() mp.set_property_bool('pause', false) end)
    end
end)
mp.register_event('end-file', function()
    stop_rife_watchdog()
    prime_token = prime_token + 1
    prime_in_flight = false
    prime_paused_at = nil
    active_engine = nil
    amf_session_mv_override = nil
    amf_applied_sig = nil
    amf_last_skip_toast_sig = nil
    amf_skip_reason = nil
end)

