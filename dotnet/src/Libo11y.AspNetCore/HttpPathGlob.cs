using System.Buffers;
using System.Text;

namespace Libo11y.AspNetCore;

internal static class HttpPathGlob
{
    private enum TokenKind { Literal, AnyCharacter, CharacterClass }

    private readonly record struct Token(
        TokenKind Kind, byte Literal = 0, List<(int Low, int High)>? Ranges = null, bool Negated = false);

    private sealed record Chunk(bool Search, List<Token> Tokens);

    internal static bool IsMatch(string pattern, string path)
    {
        ArgumentNullException.ThrowIfNull(pattern);
        ArgumentNullException.ThrowIfNull(path);
        if (pattern.AsSpan().IndexOfAny("*?[\\") < 0) return string.Equals(pattern, path, StringComparison.Ordinal);

        var chunks = Parse(Encoding.UTF8.GetBytes(pattern));
        if (chunks is null) return false;

        ReadOnlySpan<byte> remaining = Encoding.UTF8.GetBytes(path);
        for (int index = 0; index < chunks.Count; index++)
        {
            var chunk = chunks[index];
            bool last = index == chunks.Count - 1;
            if (chunk.Tokens.Count == 0) return !remaining.Contains((byte)'/');

            // Go path.Match commits to the first match of a nonfinal chunk.
            int start = 0;
            while (true)
            {
                int length = MatchPrefix(chunk.Tokens, remaining[start..]);
                if (length >= 0 && (!last || start + length == remaining.Length))
                {
                    remaining = remaining[(start + length)..];
                    break;
                }
                if (!chunk.Search || start == remaining.Length || remaining[start] == (byte)'/') return false;
                start++;
            }
        }
        return remaining.IsEmpty;
    }

    private static List<Chunk>? Parse(ReadOnlySpan<byte> pattern)
    {
        var chunks = new List<Chunk>();
        int i = 0;
        while (i < pattern.Length)
        {
            bool search = pattern[i] == (byte)'*';
            while (i < pattern.Length && pattern[i] == (byte)'*') i++;
            var tokens = new List<Token>();
            while (i < pattern.Length && pattern[i] != (byte)'*')
            {
                byte symbol = pattern[i++];
                switch (symbol)
                {
                    case (byte)'?':
                        tokens.Add(new(TokenKind.AnyCharacter));
                        break;
                    case (byte)'[':
                        bool negated = i < pattern.Length && pattern[i] == (byte)'^';
                        if (negated) i++;
                        var ranges = ReadRanges(pattern, ref i);
                        if (ranges is null) return null;
                        tokens.Add(new(TokenKind.CharacterClass, Ranges: ranges, Negated: negated));
                        break;
                    case (byte)'\\':
                        if (i == pattern.Length) return null;
                        tokens.Add(new(TokenKind.Literal, pattern[i++]));
                        break;
                    default:
                        tokens.Add(new(TokenKind.Literal, symbol));
                        break;
                }
            }
            chunks.Add(new(search, tokens));
        }
        return chunks;
    }

    private static List<(int Low, int High)>? ReadRanges(ReadOnlySpan<byte> pattern, ref int i)
    {
        var ranges = new List<(int, int)>();
        while (i < pattern.Length && pattern[i] != (byte)']')
        {
            if (!ReadClassCharacter(pattern, ref i, out int low)) return null;
            int high = low;
            if (i < pattern.Length && pattern[i] == (byte)'-')
            {
                i++;
                if (!ReadClassCharacter(pattern, ref i, out high)) return null;
            }
            ranges.Add((low, high));
        }
        if (i == pattern.Length || ranges.Count == 0) return null;
        i++;
        return ranges;
    }

    private static bool ReadClassCharacter(ReadOnlySpan<byte> pattern, ref int i, out int value)
    {
        value = 0;
        if (i == pattern.Length || pattern[i] is (byte)'-' or (byte)']') return false;
        if (pattern[i] == (byte)'\\') i++;
        if (Rune.DecodeFromUtf8(pattern[i..], out Rune rune, out int width) != OperationStatus.Done) return false;
        value = rune.Value;
        i += width;
        return true;
    }

    private static int MatchPrefix(List<Token> tokens, ReadOnlySpan<byte> path)
    {
        int i = 0;
        foreach (var token in tokens)
        {
            if (i == path.Length) return -1;
            if (token.Kind == TokenKind.Literal)
            {
                if (path[i++] != token.Literal) return -1;
                continue;
            }
            if (token.Kind == TokenKind.AnyCharacter && path[i] == (byte)'/') return -1;

            // A star searches by byte. A candidate inside a rune treats that byte as a replacement character.
            var status = Rune.DecodeFromUtf8(path[i..], out Rune rune, out int width);
            i += status == OperationStatus.Done ? width : 1;
            if (token.Ranges is not { } ranges) continue;
            bool found = false;
            foreach (var (low, high) in ranges)
            {
                if (low <= rune.Value && rune.Value <= high)
                {
                    found = true;
                    break;
                }
            }
            if (found == token.Negated) return -1;
        }
        return i;
    }
}
