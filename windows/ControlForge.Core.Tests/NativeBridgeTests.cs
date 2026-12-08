using System.IO;
using System.Text.Json;
using ControlForge.App.Bridge;
using ControlForge.App.Services;
using Xunit;

namespace ControlForge.Core.Tests;

[CollectionDefinition("RustCoreSequential", DisableParallelization = true)]
public sealed class RustCoreSequentialCollection;

[Collection("RustCoreSequential")]
public sealed class NativeBridgeTests
{
    private readonly RustCoreBridge _bridge = new();

    [Fact]
    public void Init_LightSnapshot_And_UpdateConfig_RoundTripsChinesePathsAndNamingStyle()
    {
        _bridge.Initialize();
        LightSnapshotResponse initial = _bridge.GetLightSnapshot();
        Assert.True(initial.Ok, initial.Message);
        Assert.NotNull(initial.Config);
        Assert.NotNull(initial.Recorder);
        Assert.NotNull(initial.History);

        AppConfig originalConfig = initial.Config!;
        try
        {
            var customConfig = new AppConfig
            {
                ScreenshotDir = @"C:\Users\测试用户\Pictures\控台截图",
                RecordingDir = @"C:\Users\测试用户\Videos\控台录屏",
                AutoCopyScreenshot = false,
                RecordMicrophone = true,
                RecordSystemAudio = true,
                ShowClicksInRecording = true,
                AutoAnalyzeCapture = false,
                RenameAnalyzedFiles = false,
                NamingStyle = "content_date_first"
            };

            ConfigUpdateResponse updated = _bridge.UpdateConfig(customConfig);
            Assert.True(updated.Ok, updated.Message);
            Assert.NotNull(updated.Config);
            Assert.Equal(customConfig, updated.Config!);

            LightSnapshotResponse reloaded = _bridge.GetLightSnapshot();
            Assert.True(reloaded.Ok);
            Assert.NotNull(reloaded.Config);
            Assert.Equal(customConfig, reloaded.Config!);

            ConfigUpdateResponse kindFirstResp = _bridge.UpdateConfig(new AppConfigPatch { NamingStyle = "kind_first" });
            Assert.True(kindFirstResp.Ok);
            Assert.Equal("kind_first", kindFirstResp.Config?.NamingStyle);

            ConfigUpdateResponse invalidResp = _bridge.UpdateConfig(new AppConfigPatch { NamingStyle = "invalid_style" });
            Assert.False(invalidResp.Ok);
        }
        finally
        {
            _ = _bridge.UpdateConfig(originalConfig);
        }
    }

    [Fact]
    public void RegisterCaptureRecord_UpdateMetadata_And_ClearHistory_RoundTripsAll12Fields()
    {
        _bridge.Initialize();

        string tempDir = Path.Combine(Path.GetTempPath(), $"cf_test_{Guid.NewGuid():N}");
        Directory.CreateDirectory(tempDir);
        string shotPath1 = Path.Combine(tempDir, "截屏_20261207_143012.png");
        string shotPath2 = Path.Combine(tempDir, "2026-12-07_1430_发票_阿里云_398元.png");
        string recPath = Path.Combine(tempDir, "内录_20261207_143500.mp4");

        try
        {
            File.WriteAllBytes(shotPath1, new byte[256]);
            File.WriteAllBytes(recPath, new byte[512]);

            RegisterCaptureResponse regShot = _bridge.RegisterCaptureRecord("screenshot", "region", shotPath1);
            Assert.True(regShot.Ok, regShot.Message);
            Assert.Equal(shotPath1, regShot.Path);
            Assert.Equal((ulong)256, regShot.SizeBytes);

            File.Move(shotPath1, shotPath2);
            File.WriteAllBytes(shotPath2, new byte[384]);

            UpdateMetadataResponse metaResp = _bridge.UpdateCaptureMetadata(
                oldPath: shotPath1,
                newPath: shotPath2,
                displayTitle: "阿里云_398元",
                contentDate: "2026-11-28",
                category: "发票",
                appName: "Chrome",
                summary: "浙江增值税电子普通发票 | 开票日期：2026年11月28日");

            Assert.True(metaResp.Ok, metaResp.Message);
            Assert.True(metaResp.Updated);
            Assert.Equal(shotPath2, metaResp.Path);

            RegisterCaptureResponse regRec = _bridge.RegisterCaptureRecord("recording", "sysaudio_region", recPath, 42);
            Assert.True(regRec.Ok, regRec.Message);

            LightSnapshotResponse snap = _bridge.GetLightSnapshot();
            Assert.True(snap.Ok);
            Assert.NotNull(snap.History);

            CaptureRecord? foundShot = snap.History!.FirstOrDefault(r => r.Path == shotPath2);
            Assert.NotNull(foundShot);
            Assert.False(string.IsNullOrWhiteSpace(foundShot!.Id));
            Assert.Equal("screenshot", foundShot.Kind);
            Assert.Equal("region", foundShot.Mode);
            Assert.Equal(shotPath2, foundShot.Path);
            Assert.True(foundShot.CreatedAtEpoch > 0);
            Assert.Equal((ulong)384, foundShot.SizeBytes);
            Assert.Null(foundShot.DurationSecs);
            Assert.Equal("阿里云_398元", foundShot.DisplayTitle);
            Assert.Equal("2026-11-28", foundShot.ContentDate);
            Assert.Equal("发票", foundShot.Category);
            Assert.Equal("Chrome", foundShot.AppName);
            Assert.Equal("浙江增值税电子普通发票 | 开票日期：2026年11月28日", foundShot.Summary);

            CaptureRecord? foundRec = snap.History.FirstOrDefault(r => r.Path == recPath);
            Assert.NotNull(foundRec);
            Assert.Equal("recording", foundRec!.Kind);
            Assert.Equal("sysaudio_region", foundRec.Mode);
            Assert.NotNull(foundRec.DurationSecs);
            Assert.Equal(42UL, foundRec.DurationSecs!.Value);

            BasicOperationResponse cleared = _bridge.ClearHistory();
            Assert.True(cleared.Ok, cleared.Message);

            LightSnapshotResponse afterClear = _bridge.GetLightSnapshot();
            Assert.True(afterClear.Ok);
            Assert.NotNull(afterClear.History);
            Assert.Empty(afterClear.History!);
        }
        finally
        {
            _ = _bridge.ClearHistory();
            if (Directory.Exists(tempDir))
            {
                Directory.Delete(tempDir, recursive: true);
            }
        }
    }

    [Fact]
    public void AnalyzeTextLayoutJson_RecognizesInvoiceErrorAndBlankFallback()
    {
        ulong epoch = (ulong)new DateTimeOffset(2026, 12, 7, 14, 30, 0, TimeSpan.FromHours(8)).ToUnixTimeSeconds();

        // 1. 中文电子发票（含顶部状态栏噪声时钟过滤）
        var invoiceReq = new TextLayoutAnalysisRequest
        {
            SourceKind = "screenshot",
            OriginalFilename = "截屏_20261207_143012.png",
            CapturedEpoch = epoch,
            TzOffsetSecs = 28800,
            NamingStyle = "date_first",
            Context = new CaptureContextInput
            {
                AppName = "chrome.exe",
                WindowTitle = "电子发票报销单 - Google Chrome"
            },
            Blocks =
            [
                new OcrBlockInput { Text = "14:30", X = 0.90, Y = 0.97, W = 0.06, H = 0.02, Confidence = 0.99 },
                new OcrBlockInput { Text = "浙江增值税电子普通发票", X = 0.31, Y = 0.84, W = 0.38, H = 0.045, Confidence = 0.96 },
                new OcrBlockInput { Text = "开票日期：2026年11月28日", X = 0.62, Y = 0.77, W = 0.25, H = 0.025, Confidence = 0.94 },
                new OcrBlockInput { Text = "名称：阿里云计算有限公司", X = 0.14, Y = 0.34, W = 0.30, H = 0.024, Confidence = 0.92 },
                new OcrBlockInput { Text = "价税合计（小写）¥398.00", X = 0.64, Y = 0.39, W = 0.22, H = 0.026, Confidence = 0.95 }
            ]
        };

        CaptureAnalysisResponse invoiceRes = _bridge.AnalyzeTextLayout(invoiceReq);
        Assert.True(invoiceRes.Ok, invoiceRes.Message);
        Assert.Equal("发票", invoiceRes.Category);
        Assert.Equal("阿里云_398元", invoiceRes.DisplayTitle);
        Assert.Equal("2026-11-28", invoiceRes.ContentDate);
        Assert.Equal("Chrome", invoiceRes.AppName);
        Assert.True(invoiceRes.ShouldRename);
        Assert.Equal("2026-12-07_1430_发票_阿里云_398元.png", invoiceRes.SuggestedFilename);

        // 2. 报错弹窗 + Copyright 降权过滤
        var errorReq = new TextLayoutAnalysisRequest
        {
            OriginalFilename = "err.png",
            CapturedEpoch = epoch,
            TzOffsetSecs = 28800,
            Blocks =
            [
                new OcrBlockInput { Text = "系统部署失败：504 网关超时", X = 0.10, Y = 0.80, W = 0.60, H = 0.05, Confidence = 0.96 },
                new OcrBlockInput { Text = "Copyright 2021-05-01 Example Inc.", X = 0.10, Y = 0.20, W = 0.60, H = 0.02, Confidence = 0.90 }
            ]
        };

        CaptureAnalysisResponse errorRes = _bridge.AnalyzeTextLayout(errorReq);
        Assert.True(errorRes.Ok, errorRes.Message);
        Assert.Equal("报错", errorRes.Category);
        Assert.Equal("系统部署失败：504 网关超时", errorRes.DisplayTitle);
        Assert.Null(errorRes.ContentDate);

        // 3. 纯白低方差图片保护回退
        var blankReq = new TextLayoutAnalysisRequest
        {
            OriginalFilename = "截屏_20261207_150000.png",
            CapturedEpoch = epoch,
            TzOffsetSecs = 28800,
            ImageStats = new ImageStatsInput { Width = 800, Height = 600, GrayscaleStddev = 1.2 },
            Blocks =
            [
                new OcrBlockInput { Text = "确定", X = 0.50, Y = 0.50, W = 0.10, H = 0.03, Confidence = 0.80 }
            ]
        };

        CaptureAnalysisResponse blankRes = _bridge.AnalyzeTextLayout(blankReq);
        Assert.True(blankRes.Ok, blankRes.Message);
        Assert.False(blankRes.ShouldRename);
        Assert.Equal("截屏_20261207_150000.png", blankRes.SuggestedFilename);
    }

    [Fact]
    public void AnalyzeVideoFramesJson_AggregatesWeightedFramesCorrectly()
    {
        ulong epoch = (ulong)new DateTimeOffset(2026, 12, 7, 18, 45, 0, TimeSpan.FromHours(8)).ToUnixTimeSeconds();

        var videoReq = new VideoFramesAnalysisRequest
        {
            SourceKind = "sysaudio_recording",
            OriginalFilename = "内录_20261207_184500.mp4",
            CapturedEpoch = epoch,
            TzOffsetSecs = 28800,
            NamingStyle = "kind_first",
            Context = new CaptureContextInput
            {
                AppName = "Code.exe",
                WindowTitle = "项目演示"
            },
            Frames =
            [
                new VideoFrameInput
                {
                    Weight = 3,
                    Blocks =
                    [
                        new OcrBlockInput { Text = "pub fn run_demo()", X = 0.10, Y = 0.70, W = 0.40, H = 0.03, Confidence = 0.92 },
                        new OcrBlockInput { Text = "发布于 2026-12-06", X = 0.10, Y = 0.60, W = 0.30, H = 0.025, Confidence = 0.90 }
                    ]
                },
                new VideoFrameInput
                {
                    Weight = 1,
                    Blocks =
                    [
                        new OcrBlockInput { Text = "https://example.com/docs", X = 0.10, Y = 0.80, W = 0.40, H = 0.03, Confidence = 0.90 }
                    ]
                }
            ]
        };

        CaptureAnalysisResponse videoRes = _bridge.AnalyzeVideoFrames(videoReq);
        Assert.True(videoRes.Ok, videoRes.Message);
        Assert.Equal("代码", videoRes.Category);
        Assert.Equal("VSCode_项目演示", videoRes.DisplayTitle);
        Assert.Equal("2026-12-06", videoRes.ContentDate);
        Assert.Equal("内录_20261207_1845_代码_VSCode_项目演示.mp4", videoRes.SuggestedFilename);
    }

    [Fact]
    public void FormatCaptureFilenameJson_SwitchesAllThreeNamingStyles()
    {
        ulong epoch = (ulong)new DateTimeOffset(2026, 12, 7, 14, 30, 0, TimeSpan.FromHours(8)).ToUnixTimeSeconds();

        (string Style, string Expected)[] cases =
        [
            ("date_first", "2026-12-07_1430_发票_阿里云_398元.png"),
            ("kind_first", "截屏_20261207_1430_发票_阿里云_398元.png"),
            ("content_date_first", "2026-11-28_发票_阿里云_398元.png")
        ];

        foreach ((string style, string expected) in cases)
        {
            var req = new FormatFilenameRequest
            {
                OriginalFilename = "截屏_20261207_143012.png",
                CapturedEpoch = epoch,
                TzOffsetSecs = 28800,
                NamingStyle = style,
                Analysis = new FormatAnalysisInput
                {
                    DisplayTitle = "阿里云_398元",
                    Category = "发票",
                    ContentDate = "2026-11-28",
                    Confidence = 0.90
                }
            };

            FormatFilenameResponse res = _bridge.FormatCaptureFilename(req);
            Assert.True(res.Ok, res.Message);
            Assert.True(res.ShouldRename);
            Assert.Equal(expected, res.SuggestedFilename);
        }
    }

    [Fact]
    public void HotKeyBindings_SerializationValidationAndConflictDetection_WorkWithoutHwnd()
    {
        HotKeyBindings bindings = HotKeyBindings.CreateDefaults();
        Assert.Equal(8, bindings.OrderedBindings.Count);
        Assert.Equal("Alt + Shift + C", bindings.GetBinding(HotKeyAction.TogglePanel).ShortcutText);
        Assert.Equal("Alt + Shift + 4", bindings.GetBinding(HotKeyAction.ScreenshotRegion).ShortcutText);
        Assert.Equal("Alt + Shift + V", bindings.GetBinding(HotKeyAction.VoiceAnnotateRegion).ShortcutText);

        // 仅 Shift 或无修饰键必须校验拦截
        Assert.False(HotKeyBindings.ValidateCombination(Win32Interop.MOD_SHIFT, 'A', out string? errShiftOnly));
        Assert.False(string.IsNullOrWhiteSpace(errShiftOnly));
        Assert.False(HotKeyBindings.ValidateCombination(Win32Interop.MOD_NONE, 'A', out _));
        Assert.True(HotKeyBindings.ValidateCombination(Win32Interop.MOD_CONTROL | Win32Interop.MOD_ALT, 'K', out _));

        // 内部冲突校验：将 TogglePanel 改为与 ScreenshotRegion 相同的 Alt+Shift+4
        HotKeyAction? conflict = bindings.FindInternalConflict(
            HotKeyAction.TogglePanel,
            Win32Interop.MOD_ALT | Win32Interop.MOD_SHIFT,
            '4');
        Assert.Equal(HotKeyAction.ScreenshotRegion, conflict);

        // 更改自身当前组合不应报冲突
        HotKeyAction? selfCheck = bindings.FindInternalConflict(
            HotKeyAction.TogglePanel,
            Win32Interop.MOD_ALT | Win32Interop.MOD_SHIFT,
            'C');
        Assert.Null(selfCheck);

        // JSON 持久化与恢复默认往返
        bindings.SetBinding(HotKeyAction.TogglePanel, Win32Interop.MOD_CONTROL | Win32Interop.MOD_SHIFT, 'K');
        string tempFile = Path.Combine(Path.GetTempPath(), $"cf_hotkeys_{Guid.NewGuid():N}.json");
        try
        {
            bindings.SaveToFile(tempFile);
            HotKeyBindings loaded = HotKeyBindings.LoadFromFile(tempFile);
            Assert.Equal("Ctrl + Shift + K", loaded.GetBinding(HotKeyAction.TogglePanel).ShortcutText);
            Assert.Equal("Alt + Shift + O", loaded.GetBinding(HotKeyAction.OcrRegion).ShortcutText);

            loaded.ResetDefaults();
            Assert.Equal("Alt + Shift + C", loaded.GetBinding(HotKeyAction.TogglePanel).ShortcutText);
        }
        finally
        {
            if (File.Exists(tempFile))
            {
                File.Delete(tempFile);
            }
        }
    }

    [Fact]
    public void ContractModels_V060JsonRoundTrip_PreservesPresetSensitiveBoxesAndInvoiceFields()
    {
        var cfg = new AppConfig
        {
            ScreenshotDir = @"D:\Shots",
            RecordingDir = @"D:\Recs",
            RecordingPreset = "high",
            NamingStyle = "kind_first"
        };
        string cfgJson = JsonSerializer.Serialize(cfg, RustCoreBridge.JsonOptions);
        Assert.Contains("\"recording_preset\":\"high\"", cfgJson, StringComparison.Ordinal);
        AppConfig? cfgBack = JsonSerializer.Deserialize<AppConfig>(cfgJson, RustCoreBridge.JsonOptions);
        Assert.Equal(cfg, cfgBack);

        AppConfig? legacyCfg = JsonSerializer.Deserialize<AppConfig>("{\"screenshot_dir\":\"A\"}", RustCoreBridge.JsonOptions);
        Assert.NotNull(legacyCfg);
        Assert.Equal("balanced", legacyCfg!.RecordingPreset);

        var rec = new CaptureRecord
        {
            Id = "shot-1",
            Kind = "screenshot",
            Mode = "region",
            Path = @"D:\Shots\invoice.png",
            CreatedAtEpoch = 1765110000,
            SizeBytes = 2048,
            DisplayTitle = "阿里云_398元",
            Category = "发票",
            OcrText = "浙江增值税电子普通发票 398.00",
            AmountCents = 39800,
            InvoiceNo = "24332000000123456789",
            SensitiveCount = 2,
            StoryboardPath = @"D:\Recs\story.png",
            KeyframeTimeline = "00:01|00:05"
        };
        string recJson = JsonSerializer.Serialize(rec, RustCoreBridge.JsonOptions);
        Assert.Contains("\"ocr_text\":", recJson, StringComparison.Ordinal);
        Assert.Contains("\"amount_cents\":39800", recJson, StringComparison.Ordinal);
        Assert.Contains("\"invoice_no\":\"24332000000123456789\"", recJson, StringComparison.Ordinal);
        Assert.Contains("\"sensitive_count\":2", recJson, StringComparison.Ordinal);
        CaptureRecord? recBack = JsonSerializer.Deserialize<CaptureRecord>(recJson, RustCoreBridge.JsonOptions);
        Assert.NotNull(recBack);
        Assert.Equal(39800L, recBack!.AmountCents);
        Assert.Equal("24332000000123456789", recBack.InvoiceNo);
        Assert.Equal(2u, recBack.SensitiveCount);
        Assert.Contains("24332000000123456789", recBack.SearchableText, StringComparison.Ordinal);
        Assert.Contains("浙江增值税电子普通发票", recBack.SearchableText, StringComparison.Ordinal);

        var analysis = new CaptureAnalysisResponse
        {
            Ok = true,
            Category = "发票",
            DisplayTitle = "阿里云_398元",
            OcrText = "发票代码 033002100111 价税合计 398.00",
            AmountCents = 39800,
            InvoiceNo = "033002100111",
            SensitiveBoxes =
            [
                new SensitiveBox
                {
                    Kind = "phone",
                    Label = "手机号",
                    MaskedPreview = "138****8888",
                    X = 0.12,
                    Y = 0.34,
                    W = 0.20,
                    H = 0.04
                }
            ]
        };
        string analysisJson = JsonSerializer.Serialize(analysis, RustCoreBridge.JsonOptions);
        Assert.Contains("\"sensitive_boxes\":[", analysisJson, StringComparison.Ordinal);
        Assert.Contains("\"masked_preview\":\"138****8888\"", analysisJson, StringComparison.Ordinal);
        Assert.Contains("\"amount_cents\":39800", analysisJson, StringComparison.Ordinal);
        Assert.Contains("\"invoice_no\":\"033002100111\"", analysisJson, StringComparison.Ordinal);
        Assert.Contains("\"ocr_text\":", analysisJson, StringComparison.Ordinal);
        CaptureAnalysisResponse? analysisBack = JsonSerializer.Deserialize<CaptureAnalysisResponse>(analysisJson, RustCoreBridge.JsonOptions);
        Assert.NotNull(analysisBack);
        Assert.Equal(39800L, analysisBack!.AmountCents);
        Assert.Equal("033002100111", analysisBack.InvoiceNo);
        Assert.Equal("发票代码 033002100111 价税合计 398.00", analysisBack.OcrText);
        Assert.NotNull(analysisBack.SensitiveBoxes);
        Assert.Single(analysisBack.SensitiveBoxes!);
        Assert.Equal("phone", analysisBack.SensitiveBoxes![0].Kind);
        Assert.Equal("138****8888", analysisBack.SensitiveBoxes[0].MaskedPreview);
    }
}
