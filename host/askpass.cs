using System;
using System.Text;

class AskPass {
    static int Main() {
        string p = Environment.GetEnvironmentVariable("AGY_TMP_PW");
        if (p == null) return 1;
        Console.OutputEncoding = new UTF8Encoding(false);
        Console.Write(p + "\n");
        return 0;
    }
}
