using System.Globalization;
using System.Text.Json;

namespace UsageBar;

internal static class Display
{
    public static IEnumerable<Item> SelectPeriod(this IEnumerable<Item> rows, DateOnly today, int days, bool sunday)
    {
        int start = sunday ? 0 : 1;
        return days switch
        {
            -1 => rows.Where(x=>x.Day==today.AddDays(-1)),
            -7 => rows.Period(today,1+((int)today.DayOfWeek+7-start)%7),
            -30 => rows.Period(today,today.Day),
            _ => rows.Period(today,days)
        };
    }
    public static string Short(long n) => n switch
    {
        >= 1000000 => (n/1000000d).ToString("0.0",CultureInfo.InvariantCulture)+"M",
        >= 1000 => (n/1000d).ToString("0.0",CultureInfo.InvariantCulture)+"K",
        0 => "—", _ => n.ToString()
    };
    public static string Rate(Amount a) => a.Input<=0 ? "—" : $"{100d*a.Cached/a.Input:0.0}%";
    public static string Price(double? cost) => cost is > 0 ? "≈ $" + cost.Value.ToString("0.##",CultureInfo.InvariantCulture) : "";
    static readonly Lazy<JsonElement> Catalog = new(() =>
    {
        using var stream = typeof(Display).Assembly.GetManifestResourceStream("pricing.json")!;
        using var data = JsonDocument.Parse(stream);
        return data.RootElement.Get("providers").Clone();
    });
    public static double? Estimate(IEnumerable<Item> items, int part=0)
    {
        double total = 0;
        foreach (var group in items.GroupBy(x=>x.Model))
        {
            var a = group.SumUsage();
            string model = group.Key.Split('/').Last();
            var provider = model.Split('-')[0] switch
            {
                "claude" => "anthropic","gpt" or "o1" or "o3" or "o4" or "codex" => "openai",
                "deepseek" => "deepseek","gemini" => "google", _ => null
            };
            if (provider == null) return null;
            var price = Catalog.Value.Get(provider).Get(model);
            if (price.Number("input") is not double input || price.Number("output") is not double output) return null;
            var read = price.Number("cache_read");
            var write = price.Number("cache_write");
            if ((read==null && a.Cached>0) || (write==null && a.Written>0)) return null;
            double net=(a.Input-a.Cached-a.Written)*input, generated=a.Output*output;
            double hit=a.Cached*(read??0), created=a.Written*(write??0);
            total += (part switch { 1=>net,2=>generated,3=>hit,4=>created,_=>net+generated+hit+created })/1e6;
        }
        return total;
    }
}
