(println (loop [i 0 a 0] (if (< i 10000000) (recur (inc i) (rem (* (+ a 3) 7) 1000003)) a)))
