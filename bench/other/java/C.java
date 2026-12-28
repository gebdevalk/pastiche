public class C {
  static long fib(long n){return n<2?n:fib(n-1)+fib(n-2);}
  static long steps(long n){long c=0;while(n!=1){n=n%2==0?n/2:n*3+1;c++;}return c;}
  static int it(double cr,double ci){double x=0,y=0;int n=0;while(n<100&&x*x+y*y<4){double t=x*x-y*y+cr;y=2*x*y+ci;x=t;n++;}return n;}
  public static void main(String[] a){
    switch(a[0]){
      case "loop"->{long q=0;for(int i=0;i<10000000;i++)q=(q+3)*7%1000003;System.out.println(q);}
      case "array"->{long r=0;for(int k=0;k<11;k++)r=java.util.stream.LongStream.range(0,100000).map(x->x*2).filter(x->x%3==0).sum();System.out.println(r);}
      case "fib"->System.out.println(fib(32));
      case "collatz"->{long b=0;for(long i=1;i<1000000;i++)b=Math.max(b,steps(i));System.out.println(b);}
      case "mandel"->{int s=300;long t=0;for(int j=0;j<s;j++)for(int i=0;i<s;i++)t+=it(i*2.5/s-2,j*2.5/s-1.25);System.out.println(t);}
      case "sieve"->{int n=5000000;byte[] b=new byte[n];int c=0;for(int i=2;i<n;i++)if(b[i]==0){c++;for(long j=(long)i*i;j<n;j+=i)b[(int)j]=1;}System.out.println(c);}
      case "chain"->{double t=0;for(int k=0;k<100;k++){double s=0;for(int x=0;x<100000;x++){double y=x*0.5;s+=y*y;}t+=s;}System.out.println(t);}
    }
  }
}
