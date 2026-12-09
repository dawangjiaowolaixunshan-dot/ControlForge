using System.IO;
using System.Text;
using System.Text.Json;
using ControlForge.App.Bridge;
using ControlForge.App.Services;
using Xunit;

namespace ControlForge.Core.Tests;

public sealed class BasketAndNamingTests
{
    [Fact]
    public void OcrGeometryHelper_NormalizeTopLeftToBottomLeft_HandlesBoundariesAndClamping()
    {
        // 1. 标准居中区域：左上角 (310, 108, 380, 54) on 1000x1000
        // bottom = 108 + 54 = 162 -> y = 1.0 - 0.162 = 0.838
        NormalizedOcrBox standard = OcrGeometryHelper.NormalizeTopLeftToBottomLeft(
            left: 310,
            top: 108,
            width: 380,
            height: 54,
            imageWidth: 1000,
            imageHeight: 1000);
        Assert.Equal(0.310, standard.X, 4);
        Assert.Equal(0.838, standard.Y, 4);
        Assert.Equal(0.380, standard.W, 4);
        Assert.Equal(0.054, standard.H, 4);

        // 2. 顶部边缘（top = 0, height = 40 -> y = 0.96, y + h = 1.0）
        NormalizedOcrBox topEdge = OcrGeometryHelper.NormalizeTopLeftToBottomLeft(
            left: 900,
            top: 0,
            width: 80,
            height: 40,
            imageWidth: 1000,
            imageHeight: 1000);
        Assert.Equal(0.90, topEdge.X, 4);
        Assert.Equal(0.96, topEdge.Y, 4);
        Assert.Equal(0.08, topEdge.W, 4);
        Assert.Equal(0.04, topEdge.H, 4);
        Assert.Equal(1.0, topEdge.Y + topEdge.H, 4);

        // 3. 底部边缘（top = 970, height = 30 -> y = 0.0, h = 0.03）
        NormalizedOcrBox bottomEdge = OcrGeometryHelper.NormalizeTopLeftToBottomLeft(
            left: 0,
            top: 970,
            width: 200,
            height: 30,
            imageWidth: 1000,
            imageHeight: 1000);
        Assert.Equal(0.0, bottomEdge.X, 4);
        Assert.Equal(0.0, bottomEdge.Y, 4);
        Assert.Equal(0.20, bottomEdge.W, 4);
        Assert.Equal(0.03, bottomEdge.H, 4);

        // 4. 越界负坐标与超宽超高清零/边界钳制
        NormalizedOcrBox clamped = OcrGeometryHelper.NormalizeTopLeftToBottomLeft(
            left: -50,
            top: -20,
            width: 1200,
            height: 1100,
            imageWidth: 1000,
            imageHeight: 1000);
        Assert.Equal(0.0, clamped.X, 4);
        Assert.Equal(0.0, clamped.Y, 4);
        Assert.Equal(1.0, clamped.W, 4);
        Assert.Equal(1.0, clamped.H, 4);

        // 5. 非法尺寸安全返回零矩形且不产生 NaN
        NormalizedOcrBox invalid = OcrGeometryHelper.NormalizeTopLeftToBottomLeft(
            left: 10,
            top: 10,
            width: 0,
            height: 20,
            imageWidth: 0,
            imageHeight: 100);
        Assert.Equal(new NormalizedOcrBox(0.0, 0.0, 0.0, 0.0), invalid);
    }

    [Fact]
    public void FrameFingerprintHelper_ComputesStdDevMadAndAdaptiveSampleRatios()
    {
        const int width = 64;
        const int height = 64;
        const int stride = width * 4;

        // 1. 纯白空白图 -> 标准差 < 5.5
        var blankBgra = new byte[stride * height];
        Array.Fill(blankBgra, (byte)255);
        byte[] blankGray = FrameFingerprintHelper.ComputeGray8x8(blankBgra, width, height, stride);
        Assert.Equal(64, blankGray.Length);
        Assert.All(blankGray, b => Assert.Equal((byte)255, b));
        double blankStdDev = FrameFingerprintHelper.ComputeStdDev(blankGray);
        Assert.True(blankStdDev < FrameFingerprintHelper.BlankFrameStdDevThreshold);

        // 2. 高对比度棋盘格纹理图 -> 标准差 > 5.5
        var texturedBgra = new byte[stride * height];
        for (int y = 0; y < height; y++)
        {
            for (int x = 0; x < width; x++)
            {
                bool whiteCell = ((x / 16) + (y / 16)) % 2 == 0;
                byte val = whiteCell ? (byte)245 : (byte)15;
                int idx = y * stride + x * 4;
                texturedBgra[idx] = val;
                texturedBgra[idx + 1] = val;
                texturedBgra[idx + 2] = val;
                texturedBgra[idx + 3] = 255;
            }
        }

        byte[] texturedGray = FrameFingerprintHelper.ComputeGray8x8(texturedBgra, width, height, stride);
        double texturedStdDev = FrameFingerprintHelper.ComputeStdDev(texturedGray);
        Assert.True(texturedStdDev > FrameFingerprintHelper.BlankFrameStdDevThreshold);

        // 3. MAD 静止帧去重 (< 4.0) vs 变化帧 (>= 4.0)
        var nearIdenticalGray = (byte[])texturedGray.Clone();
        nearIdenticalGray[0] = (byte)Math.Clamp(nearIdenticalGray[0] + 2, 0, 255);
        nearIdenticalGray[10] = (byte)Math.Clamp(nearIdenticalGray[10] - 2, 0, 255);
        double staticMad = FrameFingerprintHelper.ComputeMad(texturedGray, nearIdenticalGray);
        Assert.True(staticMad < FrameFingerprintHelper.DuplicateFrameMadThreshold);

        double changedMad = FrameFingerprintHelper.ComputeMad(blankGray, texturedGray);
        Assert.True(changedMad >= FrameFingerprintHelper.DuplicateFrameMadThreshold);

        // 4. 4 档自适应视频抽帧比例表
        Assert.Equal([0.50], FrameFingerprintHelper.GetSampleRatios(0.5));
        Assert.Equal([0.15, 0.50, 0.85], FrameFingerprintHelper.GetSampleRatios(1.0));
        Assert.Equal([0.15, 0.50, 0.85], FrameFingerprintHelper.GetSampleRatios(10.0));
        Assert.Equal([0.10, 0.30, 0.50, 0.70, 0.90], FrameFingerprintHelper.GetSampleRatios(45.0));
        Assert.Equal([0.10, 0.30, 0.50, 0.70, 0.90], FrameFingerprintHelper.GetSampleRatios(120.0));
        Assert.Equal([0.08, 0.22, 0.36, 0.50, 0.64, 0.78, 0.92], FrameFingerprintHelper.GetSampleRatios(185.0));
        Assert.Empty(FrameFingerprintHelper.GetSampleRatios(0.0));
        Assert.Empty(FrameFingerprintHelper.GetSampleRatios(double.NaN));
    }

    [Fact]
    public void BatchOrganizerService_ScanRenameAndUndoWithOccupiedTarget_WorksSafely()
    {
        string tempDir = Path.Combine(Path.GetTempPath(), $"cf_batch_test_{Guid.NewGuid():N}");
        Directory.CreateDirectory(tempDir);

        try
        {
            string img1 = Path.Combine(tempDir, "shot_a.png");
            string img2 = Path.Combine(tempDir, "shot_b.jpg");
            string vid1 = Path.Combine(tempDir, "rec_c.mp4");
            string zeroByte = Path.Combine(tempDir, "empty.png");
            string hiddenDot = Path.Combine(tempDir, ".dot_hidden.png");
            string hiddenAttr = Path.Combine(tempDir, "attr_hidden.png");
            string ignoredTxt = Path.Combine(tempDir, "notes.txt");
            string subDir = Path.Combine(tempDir, "nested");
            Directory.CreateDirectory(subDir);
            string nestedImg = Path.Combine(subDir, "inside.png");

            File.WriteAllBytes(img1, [1, 2, 3, 4]);
            File.WriteAllBytes(img2, [5, 6, 7, 8]);
            File.WriteAllBytes(vid1, [9, 10, 11, 12]);
            File.WriteAllBytes(zeroByte, []);
            File.WriteAllBytes(hiddenDot, [1, 2]);
            File.WriteAllBytes(hiddenAttr, [1, 2]);
            File.SetAttributes(hiddenAttr, FileAttributes.Hidden);
            File.WriteAllText(ignoredTxt, "not media");
            File.WriteAllBytes(nestedImg, [1, 2, 3]);

            // 1. 单层扫描验证
            IReadOnlyList<string> scanned = BatchOrganizerService.ScanFolder(tempDir);
            Assert.Equal(3, scanned.Count);
            Assert.Contains(img1, scanned);
            Assert.Contains(img2, scanned);
            Assert.Contains(vid1, scanned);
            Assert.DoesNotContain(zeroByte, scanned);
            Assert.DoesNotContain(hiddenDot, scanned);
            Assert.DoesNotContain(hiddenAttr, scanned);
            Assert.DoesNotContain(ignoredTxt, scanned);
            Assert.DoesNotContain(nestedImg, scanned);

            // 2. 构造两个同建议名条目，验证防重名追加 _1 且不覆盖已有文件
            const string sharedSuggestion = "2026-12-08_1000_发票_测试.png";
            var item1 = new BatchOrganizerItem(
                originalPath: img1,
                sourceKind: "screenshot",
                analysis: new CaptureAnalysisResponse { Ok = true, ShouldRename = true, SuggestedFilename = sharedSuggestion },
                capturedEpoch: 1796695200,
                tzOffsetSecs: 28800,
                suggestedFileName: sharedSuggestion,
                isSelected: true,
                skipReason: null);

            var item2 = new BatchOrganizerItem(
                originalPath: img2,
                sourceKind: "screenshot",
                analysis: new CaptureAnalysisResponse { Ok = true, ShouldRename = true, SuggestedFilename = sharedSuggestion },
                capturedEpoch: 1796695200,
                tzOffsetSecs: 28800,
                suggestedFileName: sharedSuggestion,
                isSelected: true,
                skipReason: null);

            // 未勾选的第三项不应改名
            var item3 = new BatchOrganizerItem(
                originalPath: vid1,
                sourceKind: "recording",
                analysis: new CaptureAnalysisResponse { Ok = true, ShouldRename = false, SuggestedFilename = "rec_c.mp4" },
                capturedEpoch: 1796695200,
                tzOffsetSecs: 28800,
                suggestedFileName: "rec_c.mp4",
                isSelected: false,
                skipReason: "低置信度，保留原名");
            Assert.False(item3.CanSelect);
            Assert.False(item3.IsSelected);

            List<BatchRenamePair> pairs = BatchOrganizerService.ExecuteBatchRename([item1, item2, item3]);
            Assert.Equal(2, pairs.Count);
            Assert.Equal(Path.Combine(tempDir, "2026-12-08_1000_发票_测试.png"), pairs[0].NewPath);
            Assert.Equal(Path.Combine(tempDir, "2026-12-08_1000_发票_测试_1.png"), pairs[1].NewPath);
            Assert.True(File.Exists(pairs[0].NewPath));
            Assert.True(File.Exists(pairs[1].NewPath));
            Assert.False(File.Exists(img1));
            Assert.False(File.Exists(img2));
            Assert.True(File.Exists(vid1));

            // 3. 模拟原路径 img1 被新文件占用，验证一键逆序撤销安全跳过 img1 而不覆盖，同时 100% 恢复 img2
            File.WriteAllText(img1, "occupant");

            BatchUndoOutcome undoOutcome = BatchOrganizerService.UndoBatchRename(pairs);
            Assert.Equal(1, undoOutcome.RestoredCount);
            Assert.Equal(1, undoOutcome.SkippedCount);
            Assert.Single(undoOutcome.RestoredPairs);
            Assert.Equal(img2, undoOutcome.RestoredPairs[0].OldPath);

            // img1 占位文件未被覆盖，原新文件仍保留；img2 已恢复
            Assert.Equal("occupant", File.ReadAllText(img1));
            Assert.True(File.Exists(pairs[0].NewPath));
            Assert.True(File.Exists(img2));
            Assert.False(File.Exists(pairs[1].NewPath));

            // 清理占用后再撤销剩余一项，验证 100% 恢复
            File.Delete(img1);
            BatchUndoOutcome secondUndo = BatchOrganizerService.UndoBatchRename([pairs[0]]);
            Assert.Equal(1, secondUndo.RestoredCount);
            Assert.Equal(0, secondUndo.SkippedCount);
            Assert.True(File.Exists(img1));
        }
        finally
        {
            if (Directory.Exists(tempDir))
            {
                Directory.Delete(tempDir, recursive: true);
            }
        }
    }

    [Fact]
    public void BatchOrganizerService_RecomputeSuggestions_UpdatesStyleViaRustCoreWithoutOcr()
    {
        ulong epoch = (ulong)new DateTimeOffset(2026, 12, 7, 14, 30, 0, TimeSpan.FromHours(8)).ToUnixTimeSeconds();
        var bridge = new RustCoreBridge();

        var item = new BatchOrganizerItem(
            originalPath: @"C:\Temp\截屏_20261207_143012.png",
            sourceKind: "screenshot",
            analysis: new CaptureAnalysisResponse
            {
                Ok = true,
                Category = "发票",
                DisplayTitle = "阿里云_398元",
                ContentDate = "2026-11-28",
                Confidence = 0.92,
                ShouldRename = true,
                SuggestedFilename = "2026-12-07_1430_发票_阿里云_398元.png"
            },
            capturedEpoch: epoch,
            tzOffsetSecs: 28800,
            suggestedFileName: "2026-12-07_1430_发票_阿里云_398元.png",
            isSelected: true,
            skipReason: null);

        BatchOrganizerService.RecomputeSuggestions([item], "kind_first", bridge.FormatCaptureFilename);
        Assert.Equal("截屏_20261207_1430_发票_阿里云_398元.png", item.SuggestedFileName);
        Assert.True(item.IsSelected);

        BatchOrganizerService.RecomputeSuggestions([item], "content_date_first", bridge.FormatCaptureFilename);
        Assert.Equal("2026-11-28_发票_阿里云_398元.png", item.SuggestedFileName);
        Assert.True(item.IsSelected);
    }

    [Fact]
    public void VideoBasketExporter_ExportsManifestMarkdownAndPrompt_WithoutClipboardDependency()
    {
        string tempDir = Path.Combine(Path.GetTempPath(), $"cf_basket_test_{Guid.NewGuid():N}");
        string sourceDir = Path.Combine(tempDir, "sources");
        string exportBaseDir = Path.Combine(tempDir, "exports");
        Directory.CreateDirectory(sourceDir);
        Directory.CreateDirectory(exportBaseDir);

        try
        {
            string shotPath = Path.Combine(sourceDir, "报销发票_阿里云.png");
            string recPath = Path.Combine(sourceDir, "演示操作_代码调试.mp4");
            File.WriteAllBytes(shotPath, [0x89, 0x50, 0x4E, 0x47, 1, 2, 3]);
            File.WriteAllBytes(recPath, [0x00, 0x00, 0x00, 0x20, 4, 5, 6]);

            var items = new List<VideoBasketItem>
            {
                new()
                {
                    SourcePath = shotPath,
                    Kind = "screenshot",
                    Note = "第一张：报销金额核对",
                    DisplayTitle = "阿里云_398元",
                    Category = "发票",
                    ContentDate = "2026-11-28",
                    CapturedAt = "2026-12-07 14:30",
                    AppName = "Chrome",
                    Summary = "浙江增值税电子普通发票"
                },
                new()
                {
                    SourcePath = recPath,
                    Kind = "recording",
                    Note = "第二段：接口报错复现",
                    DurationSecs = 75,
                    DisplayTitle = "VSCode_调试",
                    Category = "代码",
                    CapturedAt = "2026-12-07 15:05",
                    AppName = "VSCode",
                    Summary = "定位 504 超时"
                }
            };

            ExportedAIBundle bundle = VideoBasketExporter.ExportBundle(
                items,
                exportBaseDir,
                copyPromptToClipboard: false);

            Assert.Equal(2, bundle.ItemCount);
            Assert.StartsWith("Agent素材包_", Path.GetFileName(bundle.BundleDir), StringComparison.Ordinal);
            Assert.True(Directory.Exists(bundle.BundleDir));
            Assert.True(File.Exists(bundle.ManifestPath));
            Assert.True(File.Exists(bundle.MarkdownPath));

            string copiedShot = Path.Combine(bundle.BundleDir, "01_截屏_报销发票_阿里云.png");
            string copiedRec = Path.Combine(bundle.BundleDir, "02_录屏_演示操作_代码调试.mp4");
            Assert.True(File.Exists(copiedShot));
            Assert.True(File.Exists(copiedRec));

            // 校验 manifest.json 全字段与 UTF-8 无 BOM 中文编码
            byte[] manifestBytes = File.ReadAllBytes(bundle.ManifestPath);
            Assert.False(manifestBytes.Length >= 3 && manifestBytes[0] == 0xEF && manifestBytes[1] == 0xBB && manifestBytes[2] == 0xBF);
            string manifestRaw = Encoding.UTF8.GetString(manifestBytes);
            Assert.Contains("报销金额核对", manifestRaw, StringComparison.Ordinal);

            using JsonDocument doc = JsonDocument.Parse(manifestRaw);
            JsonElement root = doc.RootElement;
            Assert.Equal("ControlForge", root.GetProperty("generator").GetString());
            Assert.Equal("0.6.0", root.GetProperty("version").GetString());
            Assert.False(string.IsNullOrWhiteSpace(root.GetProperty("created_at").GetString()));
            Assert.Equal(bundle.BundleDir, root.GetProperty("bundle_dir").GetString());

            JsonElement manifestItems = root.GetProperty("items");
            Assert.Equal(2, manifestItems.GetArrayLength());

            JsonElement first = manifestItems[0];
            Assert.Equal(1, first.GetProperty("order").GetInt32());
            Assert.Equal("screenshot", first.GetProperty("kind").GetString());
            Assert.Equal("截屏", first.GetProperty("label").GetString());
            Assert.Equal("01_截屏_报销发票_阿里云.png", first.GetProperty("file_name").GetString());
            Assert.Equal(copiedShot, first.GetProperty("path").GetString());
            Assert.Equal("第一张：报销金额核对", first.GetProperty("note").GetString());
            Assert.Equal("阿里云_398元", first.GetProperty("display_title").GetString());
            Assert.Equal("发票", first.GetProperty("category").GetString());
            Assert.Equal("2026-11-28", first.GetProperty("content_date").GetString());
            Assert.Equal("2026-12-07 14:30", first.GetProperty("captured_at").GetString());
            Assert.Equal("Chrome", first.GetProperty("app_name").GetString());
            Assert.Equal("浙江增值税电子普通发票", first.GetProperty("summary").GetString());

            JsonElement second = manifestItems[1];
            Assert.Equal(2, second.GetProperty("order").GetInt32());
            Assert.Equal("recording", second.GetProperty("kind").GetString());
            Assert.Equal("录屏", second.GetProperty("label").GetString());
            Assert.Equal(75UL, second.GetProperty("duration_secs").GetUInt64());

            // 校验 素材清单.md
            string markdown = File.ReadAllText(bundle.MarkdownPath, Encoding.UTF8);
            Assert.Contains("# 控台 AI Agent 素材清单", markdown, StringComparison.Ordinal);
            Assert.Contains("共包含素材：`2` 项", markdown, StringComparison.Ordinal);
            Assert.Contains("01_截屏_报销发票_阿里云.png", markdown, StringComparison.Ordinal);
            Assert.Contains("02_录屏_演示操作_代码调试.mp4", markdown, StringComparison.Ordinal);
            Assert.Contains("（时长 01:15）", markdown, StringComparison.Ordinal);
            Assert.Contains("第一张：报销金额核对", markdown, StringComparison.Ordinal);
            Assert.Contains("内容日期：2026-11-28", markdown, StringComparison.Ordinal);

            // 校验提示词
            Assert.Contains(bundle.BundleDir, bundle.PromptText, StringComparison.Ordinal);
            Assert.Contains(bundle.ManifestPath, bundle.PromptText, StringComparison.Ordinal);
            Assert.Contains($"1. [截屏] {copiedShot} ｜ 说明：第一张：报销金额核对", bundle.PromptText, StringComparison.Ordinal);
            Assert.Contains($"2. [录屏] {copiedRec}（时长 01:15） ｜ 说明：第二段：接口报错复现", bundle.PromptText, StringComparison.Ordinal);
        }
        finally
        {
            if (Directory.Exists(tempDir))
            {
                Directory.Delete(tempDir, recursive: true);
            }
        }
    }
}
