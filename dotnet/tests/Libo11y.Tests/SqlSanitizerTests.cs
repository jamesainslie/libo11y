using System.Text;
using Libo11y.Db;
using Xunit;

namespace Libo11y.Tests;

public sealed class SqlSanitizerTests
{
    [Theory]
    [InlineData("postgresql", "SELECT $$private$$, $tag$another$tag$, $1", "SELECT ?, ?, $1")]
    [InlineData("postgresql", "SELECT $tag\u00a0$private-value$tag\u00a0$", "SELECT ?")]
    [InlineData("postgresql", """SELECT E'it\'s private', e'a\\' FROM t""", "SELECT ?, ? FROM t")]
    [InlineData("postgresql", "SELECT a /* outer /* inner */ private */ FROM t", "SELECT a FROM t")]
    [InlineData("postgresql", """SELECT "column1", 1_000, .5e3, 0xFF, a[1:5] FROM t""", """SELECT "column1", ?, ?, ?, a[?:?] FROM t""")]
    [InlineData("mysql", """SELECT "private", 'it''s private', X'FF', B'01', _utf8mb4'private'""", "SELECT ?, ?, X?, B?, _utf8mb4?")]
    [InlineData("mysql", "SELECT a--'first\nprivate' FROM t", "SELECT a--? FROM t")]
    [InlineData("mariadb", "SELECT column1 # private\nFROM t", "SELECT column1 FROM t")]
    [InlineData("sqlite", """SELECT [O'Brien], "private", ?1, :5, $d::e, $f(private) FROM t""", "SELECT [O'Brien], ?, ?1, :5, $d::e, ? FROM t")]
    [InlineData("sqlite", """SELECT "unterminated private""", "SELECT ?")]
    public void Sanitize_RemovesLiteralsAndCommentsAccordingToDialect(string system, string sql, string expected)
    {
        Assert.Equal(expected, SqlSanitizer.Sanitize(sql, system));
    }

    [Theory]
    [InlineData("postgresql", """SELECT 'a\'private' FROM t""")]
    [InlineData("mysql", """SELECT 'a\'private' FROM t""")]
    [InlineData("mysql", """SELECT "a\"private" FROM t""")]
    [InlineData("mysql", "SELECT /*!50000 'first*/private' */ 1")]
    [InlineData("mariadb", "SELECT /*M!100100 'first*/private' */ 1")]
    [InlineData("mssql", "SELECT 'private'")]
    public void Sanitize_OmitsTextFromAmbiguousOrUnsupportedStatements(string system, string sql)
    {
        Assert.Null(SqlSanitizer.Sanitize(sql, system));
    }

    [Fact]
    public void Sanitize_BoundsUtf8WithoutSplittingAUnicodeScalar()
    {
        string prefix = "SELECT " + new string('x', 4088);
        var sanitized = Assert.IsType<string>(SqlSanitizer.Sanitize(prefix + "🚀suffix", "postgresql"));
        Assert.Equal(prefix, sanitized);
        Assert.Equal(4095, Encoding.UTF8.GetByteCount(sanitized));
    }
}
