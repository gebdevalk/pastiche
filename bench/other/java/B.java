import java.util.*;
public class B {
  record P(long x,long y){}
  static long gcd(long a,long b){ while(b!=0){long t=a%b;a=b;b=t;} return a; }
  public static void main(String[] a){
    switch(a[0]){
      case "float"->{double x=0;for(int i=0;i<3000000;i++)x=(x+1.5)*0.999;System.out.println(x);}
      case "ratio"->{long n=0,d=1;for(int i=1;i<1000000;i++){long q=i%10+1,nn=n*q+d,nd=d*q,g=gcd(nn,nd);n=nn/g;d=nd/g;}System.out.println(n+"/"+d);}
      case "struct"->{long s=0;for(int i=0;i<2000000;i++){P p=new P(i,2);s+=p.x()+p.y();}System.out.println(s);}
      case "map"->{var m=new HashMap<Long,Long>();for(long i=0;i<500000;i++)m.put(i%1000,i);long s=0;for(long i=0;i<500000;i++)s+=m.get(i%1000);System.out.println(s);}
      case "text"->{long s=0;for(int i=0;i<500000;i++)s+=("item "+i+" x").length();System.out.println(s);}
    }
  }
}
