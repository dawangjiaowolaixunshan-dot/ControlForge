using System.Text.Json;
using ControlForge.App.Bridge;
using ControlForge.App.Services;
using ControlForge.App.State;
using Xunit;

namespace ControlForge.Core.Tests;

public sealed class ImageRedactionTests
{
    [Fact]
    public void ToTopLeftPixelRect_ConvertsBottomLeftNormalizedCoordsAccurately()
    {
        // 顶原点 (x=20, y=10, w=30, h=15) 在 100x100 图像中对应的左下角归一化框：
        // x=0.20, w=0.30, y=1.0 - (10+15)/100 = 0.75, h=0.15
        var box = new SensitiveBox { X = 0.20, Y = 0.75, W = 0.30, H = 0.15 };
        (int x, int y, int w, int h) = ImageRedactionService.ToTopLeftPixelRect(box, 100, 100);
        Assert.Equal(20, x);
        Assert.Equal(10, y);
        Assert.Equal(30, w);
        Assert.Equal(15, h);

        // 顶边极限 (top=0, h=20) -> bottom-left y=0.80, h=0.20
        (int tx, int ty, int tw, int th) = ImageRedactionService.ToTopLeftPixelRect(
            new SensitiveBox { X = 0.0, Y = 0.80, W = 0.50, H = 0.20 }, 100, 100);
        Assert.Equal((0, 0, 50, 20), (tx, ty, tw, th));

        // 底边极限 (top=85, h=15) -> bottom-left y=0.0, h=0.15
        (int bx, int by, int bw, int bh) = ImageRedactionService.ToTopLeftPixelRect(
            new SensitiveBox { X = 0.50, Y = 0.0, W = 0.50, H = 0.15 }, 100, 100);
        Assert.Equal((50, 85, 50, 15), (bx, by, bw, bh));
    }

    [Fact]
    public void ApplyRedactionToBgra32_Mosaic_ComputesDeterministicBlockMeansAndPreservesOutsidePixels()
    {
        const int width = 8;
        const int height = 8;
        const int stride = width * 4;
        var original = new byte[stride * height];

        // 初始化背景为独特渐变值，便于校验框外像素 100% 不变
        for (int y = 0; y < height; y++)
        {
            for (int x = 0; x < width; x++)
            {
                int idx = y * stride + x * 4;
                original[idx] = (byte)(10 + x * 5);     // B
                original[idx + 1] = (byte)(20 + y * 5); // G
                original[idx + 2] = (byte)(30 + x + y); // R
                original[idx + 3] = 255;                // A
            }
        }

        // 在顶原点 [2..6) x [2..6) 区域设置已知像素：
        // 左半 2x4 块设 B=0, 右半 2x4 块设 B=200，期望 blockSize=2 的两个 2x2 块分别精确均值为 (0, 200) 或局部均值
        for (int y = 2; y < 6; y++)
        {
            for (int x = 2; x < 6; x++)
            {
                int idx = y * stride + x * 4;
                byte bVal = x < 4 ? (byte)((y - 2) * 10) : (byte)(100 + (x - 4) * 20);
                original[idx] = bVal;
                original[idx + 1] = 80;
                original[idx + 2] = 160;
                original[idx + 3] = 255;
            }
        }

        var pixels = (byte[])original.Clone();
        // 顶原点 [2..6) x [2..6) on 8x8 -> x=0.25, w=0.50, y=1.0 - 6/8 = 0.25, h=0.50
        var box = new SensitiveBox { X = 0.25, Y = 0.25, W = 0.50, H = 0.50 };

        ImageRedactionService.ApplyRedactionToBgra32(pixels, width, height, stride, [box], WindowsRedactionStyle.Mosaic, blockSize: 2);

        // 左上 2x2 块 (x=2..4, y=2..4): y=2 时 B=0, y=3 时 B=10 -> 均值 = (0+0+10+10)/4 = 5
        for (int y = 2; y < 4; y++)
        {
            for (int x = 2; x < 4; x++)
            {
                int idx = y * stride + x * 4;
                Assert.Equal(5, pixels[idx]);
                Assert.Equal(80, pixels[idx + 1]);
                Assert.Equal(160, pixels[idx + 2]);
                Assert.Equal(255, pixels[idx + 3]);
            }
        }

        // 右上 2x2 块 (x=4..6, y=2..4): x=4 时 B=100, x=5 时 B=120 -> 均值 = (100+120+100+120)/4 = 110
        for (int y = 2; y < 4; y++)
        {
            for (int x = 4; x < 6; x++)
            {
                int idx = y * stride + x * 4;
                Assert.Equal(110, pixels[idx]);
            }
        }

        // 框外所有像素必须 100% 原样保留
        for (int y = 0; y < height; y++)
        {
            for (int x = 0; x < width; x++)
            {
                if (x >= 2 && x < 6 && y >= 2 && y < 6) continue;
                int idx = y * stride + x * 4;
                Assert.Equal(original[idx], pixels[idx]);
                Assert.Equal(original[idx + 1], pixels[idx + 1]);
                Assert.Equal(original[idx + 2], pixels[idx + 2]);
                Assert.Equal(original[idx + 3], pixels[idx + 3]);
            }
        }
    }

    [Fact]
    public void ApplyRedactionToBgra32_Blackout_FillsExactColorAndClampsOutOfBoundsSafely()
    {
        const int width = 10;
        const int height = 10;
        const int stride = width * 4 + 8; // 带非紧密行距 padding，验证 stride 处理
        var original = new byte[stride * height];
        for (int i = 0; i < original.Length; i++) original[i] = (byte)(i % 251);

        var pixels = (byte[])original.Clone();

        // 构造越界敏感框（X=-0.2, Y=-0.1, W=0.5, H=0.4 -> 顶原点 X 裁剪到 [0..3), Y 裁剪到 [7..10)）
        // 以及非法 NaN / 零宽高框（应安全跳过不抛异常）
        IReadOnlyList<SensitiveBox> boxes =
        [
            new SensitiveBox { X = -0.2, Y = -0.1, W = 0.5, H = 0.4 },
            new SensitiveBox { X = double.NaN, Y = 0.2, W = 0.2, H = 0.2 },
            new SensitiveBox { X = 0.5, Y = 0.5, W = 0.0, H = 0.1 },
            new SensitiveBox { X = 1.5, Y = 0.5, W = 0.2, H = 0.2 }
        ];

        ImageRedactionService.ApplyRedactionToBgra32(pixels, width, height, stride, boxes, WindowsRedactionStyle.Blackout);

        for (int y = 0; y < height; y++)
        {
            for (int x = 0; x < width; x++)
            {
                int idx = y * stride + x * 4;
                bool inside = x < 3 && y >= 7;
                if (inside)
                {
                    Assert.Equal(0x20, pixels[idx]);     // B
                    Assert.Equal(0x18, pixels[idx + 1]); // G
                    Assert.Equal(0x14, pixels[idx + 2]); // R
                    Assert.Equal(0xFF, pixels[idx + 3]); // A
                }
                else
                {
                    Assert.Equal(original[idx], pixels[idx]);
                    Assert.Equal(original[idx + 1], pixels[idx + 1]);
                    Assert.Equal(original[idx + 2], pixels[idx + 2]);
                    Assert.Equal(original[idx + 3], pixels[idx + 3]);
                }
            }
        }
    }

    [Fact]
    public void BuildMcpConfigSnippet_ProducesValidJsonWithMcpFlag()
    {
        string json = ControlCenterStore.BuildMcpConfigSnippet();
        using JsonDocument doc = JsonDocument.Parse(json);
        JsonElement server = doc.RootElement.GetProperty("mcpServers").GetProperty("controlforge");
        Assert.False(string.IsNullOrWhiteSpace(server.GetProperty("command").GetString()));
        JsonElement args = server.GetProperty("args");
        Assert.Equal(1, args.GetArrayLength());
        Assert.Equal("--mcp", args[0].GetString());
    }
}
