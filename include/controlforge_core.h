#ifndef CONTROLFORGE_CORE_H
#define CONTROLFORGE_CORE_H

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

void cf_init(void);
void cf_shutdown(void);
void cf_string_free(char *ptr);

char *cf_get_snapshot(void);
char *cf_get_light_snapshot(void);

char *cf_start_recording_fullscreen(bool with_mic, bool show_clicks);
char *cf_start_recording_fullscreen_display(uint32_t display_index, bool with_mic, bool show_clicks);
char *cf_start_recording_region(int32_t x, int32_t y, int32_t width, int32_t height, bool with_mic, bool show_clicks);
char *cf_stop_recording(void);
char *cf_emergency_reset_recording(void);

char *cf_take_screenshot(int32_t mode);
char *cf_take_temp_region_screenshot(void);
char *cf_register_capture_record(const char *kind, const char *mode, const char *path, int64_t duration_secs);
char *cf_remove_history_item(const char *path, bool delete_file);

char *cf_set_keep_awake(bool enabled);
char *cf_set_wifi_enabled(bool enabled);
char *cf_set_dark_mode(bool enabled);

char *cf_update_config(const char *config_json);
char *cf_clear_history(void);
char *cf_update_capture_metadata(
    const char *old_path, const char *new_path, const char *display_title,
    const char *content_date, const char *category, const char *app_name, const char *summary
);
char *cf_update_capture_metadata_json(const char *payload_json);

char *cf_analyze_text_layout_json(const char *input_json);
char *cf_analyze_video_frames_json(const char *input_json);
char *cf_format_capture_filename_json(const char *input_json);
char *cf_export_basket_json(const char *input_json);
char *cf_batch_rename_json(const char *input_json);
char *cf_search_history_json(const char *query_json);
char *cf_get_basket_json(void);
char *cf_save_basket_json(const char *basket_json);
char *cf_export_reimbursement_json(const char *input_json);
char *cf_export_bug_report_json(const char *input_json);
int32_t cf_run_mcp_stdio(void);
char *cf_run_cli_json(const char *args_json);

#ifdef __cplusplus
}
#endif
#endif
