#ifndef CONTROLFORGE_CORE_H
#define CONTROLFORGE_CORE_H

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// 初始化与退出清理（退出时自动停止托管的录屏与防休眠进程）
void cf_init(void);
void cf_shutdown(void);

// 释放所有由 Rust 分配并返回的 UTF-8 JSON 字符串
void cf_string_free(char *ptr);

// 读取完整实时状态快照（录屏状态、外部残留进程、防休眠、Wi-Fi、深色模式、配置、最近记录）
char *cf_get_snapshot(void);

// 极轻状态快照（零外部子进程：仅返回录屏状态机、防休眠、配置与历史，供后台高频巡检）
char *cf_get_light_snapshot(void);

// 录屏控制：全屏 / 精确选区 / 优雅停止（超时自动强杀） / 急救复位（含清理苹果卡死录屏）
char *cf_start_recording_fullscreen(bool with_mic, bool show_clicks);
char *cf_start_recording_region(int32_t x, int32_t y, int32_t width, int32_t height, bool with_mic, bool show_clicks);
char *cf_stop_recording(void);
char *cf_emergency_reset_recording(void);

// 极速无动画截屏：mode 0=选区, 1=全屏, 2=窗口
char *cf_take_screenshot(int32_t mode);

// 无痕选区截屏到临时文件（供离线文字识别 OCR / 口播批注使用，不污染用户目录）
char *cf_take_temp_region_screenshot(void);

// 登记外部合成产物（如口播批注成品图或原生内录视频）到最近历史记录；duration_secs < 0 表示无时长
char *cf_register_capture_record(const char *kind, const char *mode, const char *path, int64_t duration_secs);

// 系统开关控制
char *cf_set_keep_awake(bool enabled);
char *cf_set_wifi_enabled(bool enabled);
char *cf_set_dark_mode(bool enabled);

// 配置与历史管理
char *cf_update_config(const char *config_json);
char *cf_clear_history(void);

// 原地更新指定捕获记录的路径与离线分析元数据（任意可选参数传 NULL 或空串表示清空/不修改路径）
char *cf_update_capture_metadata(
    const char *old_path,
    const char *new_path,
    const char *display_title,
    const char *content_date,
    const char *category,
    const char *app_name,
    const char *summary
);

// 纯离线单图/单帧 OCR 版面分析（返回建议分类、标题、内容日期、摘要与建议文件名 JSON）
char *cf_analyze_text_layout_json(const char *input_json);

// 跨帧视频 OCR 投票聚合分析（结合抽帧权重与窗口上下文返回最终建议文件名 JSON）
char *cf_analyze_video_frames_json(const char *input_json);

// 根据已有分析结果与目标命名风格（date_first / kind_first / content_date_first）瞬时重算建议文件名
char *cf_format_capture_filename_json(const char *input_json);

#ifdef __cplusplus
}
#endif

#endif // CONTROLFORGE_CORE_H
