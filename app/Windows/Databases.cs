using System.Text;
using System.Text.Json;
using Microsoft.Data.Sqlite;
using static UsageBar.Fields;

namespace UsageBar;

internal static class Databases
{
    public static Log Read(Source file, string stamp)
    {
        using var db = new SqliteConnection(new SqliteConnectionStringBuilder {
            DataSource = file.Path, Mode = SqliteOpenMode.ReadOnly, Pooling = false, DefaultTimeout = 2
        }.ToString());
        db.Open();
        using var cmd = db.CreateCommand();
        cmd.CommandText = "PRAGMA trusted_schema=OFF; PRAGMA query_only=ON";
        cmd.ExecuteNonQuery();
        var calls = new List<Call>();
        int invalid = 0;
        string session = Hash(file.Session);
        if (file.Kind == "opencode")
        {
            cmd.CommandText = "SELECT session_id,time_created,data FROM message";
            using var rows = cmd.ExecuteReader();
            while (rows.Read())
            {
                if (rows.IsDBNull(2)) continue;
                try
                {
                    using var json = JsonDocument.Parse(rows.GetString(2));
                    var m = json.RootElement;
                    if (m.Str("role") != "assistant") continue;
                    var u = m.Get("tokens");
                    var cache = u.Get("cache");
                    long read = cache.N("read");
                    var a = new Amount(u.N("input") + read + cache.N("write"), u.N("output") + u.N("reasoning"), read, cache.N("write"));
                    if (a.Total > 0)
                        calls.Add(new(DateTimeOffset.FromUnixTimeMilliseconds(rows.GetInt64(1)),
                            Model(m.Str("modelID")), a, Session: Hash(rows.GetString(0))));
                }
                catch (Exception e) when (e is JsonException or ArgumentOutOfRangeException) { invalid++; }
            }
        }
        else
        {
            var tables = new HashSet<string>();
            cmd.CommandText = "SELECT name FROM sqlite_master WHERE type='table'";
            using (var tableNames = cmd.ExecuteReader()) while (tableNames.Read()) tables.Add(tableNames.GetString(0));
            var byId = new Dictionary<string,DateTimeOffset>();
            var byIndex = new Dictionary<long,DateTimeOffset>();
            DateTimeOffset fallback = File.GetLastWriteTimeUtc(file.Path);
            if (tables.Contains("trajectory_metadata_blob"))
            {
                cmd.CommandText = "SELECT data FROM trajectory_metadata_blob LIMIT 1";
                if (cmd.ExecuteScalar() is byte[] bytes) fallback = new Proto(bytes).Child(2).Time ?? fallback;
            }
            // Newer Antigravity builds store the time in step metadata instead.
            if (tables.Contains("steps"))
            {
                cmd.CommandText = "SELECT metadata FROM steps WHERE step_type=15 AND metadata IS NOT NULL";
                using var steps = cmd.ExecuteReader();
                while (steps.Read())
                {
                    var step = new Proto((byte[])steps[0]);
                    if (step.Child(1).Time is not DateTimeOffset time) continue;
                    if (step.Child(9).Text(11) is string id) byId[id] = time;
                    if (step.Child(20).Number(3) is long pos) byIndex[pos] = time;
                }
            }
            cmd.CommandText = "SELECT idx,data FROM gen_metadata WHERE data IS NOT NULL ORDER BY idx";
            using var rows = cmd.ExecuteReader();
            while (rows.Read())
            {
                try
                {
                    var chat = new Proto((byte[])rows[1]).Child(1);
                    var u = chat.Child(4);
                    long thinking = u.N(9);
                    var a = new Amount(u.N(2) + u.N(4) + u.N(5),
                        u.N(10) > 0 ? thinking + u.N(10) : Math.Max(thinking,u.N(3)), u.N(5),u.N(4));
                    if (a.Total == 0) continue;
                    long idx = rows.GetInt64(0);
                    var rid = u.Text(11);
                    var at = chat.Child(9).Child(4).Time ?? byId.GetValueOrDefault(rid ?? "",
                        byIndex.GetValueOrDefault(idx,fallback));
                    var name = chat.Text(19);
                    calls.Add(new(at, Model(name == null || name == "gemini-default" ? chat.Text(21) : name),
                        a, session + "/" + (rid == null ? idx.ToString() : Hash(rid))));
                }
                catch (Exception e) when (e is InvalidDataException or EndOfStreamException or FormatException or OverflowException)
                { invalid++; }
            }
        }
        return new(file.Provider,file.Kind,stamp,session,calls,Invalid:invalid);
    }

    // Only the numbered usage / timestamp fields from AntigravityProvider.swift.
    sealed class Proto
    {
        readonly Dictionary<int,long> values = [];
        readonly Dictionary<int,byte[]> blobs = [];
        public Proto(byte[] bytes)
        {
            using var reader = new BinaryReader(new MemoryStream(bytes));
            while (reader.BaseStream.Position < bytes.Length)
            {
                int tag = reader.Read7BitEncodedInt();
                int field = tag >> 3;
                if (field <= 0) throw new InvalidDataException();
                switch (tag & 7)
                {
                    case 0: values[field] = reader.Read7BitEncodedInt64(); break;
                    case 1: reader.ReadUInt64(); break;
                    case 2:
                        int size = reader.Read7BitEncodedInt();
                        if (size < 0 || size > bytes.Length - reader.BaseStream.Position) throw new InvalidDataException();
                        blobs[field] = reader.ReadBytes(size);
                        break;
                    case 5: reader.ReadUInt32(); break;
                    default: throw new InvalidDataException();
                }
            }
        }
        public Proto Child(int n) => new(blobs.GetValueOrDefault(n,Array.Empty<byte>()));
        public string? Text(int n) => blobs.TryGetValue(n,out var b) && b.Length > 0 ? Encoding.UTF8.GetString(b) : null;
        public long? Number(int n) => values.TryGetValue(n,out long v) ? v : null;
        public long N(int n) => Number(n) is long v and >= 0 and < 1_000_000_000_000 ? v : 0;
        public DateTimeOffset? Time => N(1) is >= 1577836800 and <= 4102444800 ? DateTimeOffset.FromUnixTimeSeconds(N(1)) : null;
    }
}
