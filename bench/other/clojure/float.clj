(println (loop [i 0 a 0.0] (if (< i 3000000) (recur (inc i) (* (+ a 1.5) 0.999)) a)))
