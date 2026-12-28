import java.io.*;
public class W {
  public static void main(String[] a) throws Exception {
    var out = System.out; var kept = new ByteArrayOutputStream(); System.setOut(new PrintStream(kept));
    var m = Class.forName(a[0]).getMethod("main", String[].class);
    double best = 1e18; long spent = 0; int runs = 0;
    while (runs < 20 && (runs < 3 || spent < 25_000_000_000L)) {
      kept.reset(); long t = System.nanoTime(); m.invoke(null, (Object) new String[]{a[1]}); long d = System.nanoTime() - t;
      best = Math.min(best, d / 1e6); spent += d; runs++;
    }
    out.println("BEST " + best + " " + kept.toString().trim().split("\\s+")[0]);
  }
}
