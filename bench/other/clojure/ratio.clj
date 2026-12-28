(println (loop [i 1 a (/ 0 1)] (if (< i 1000000) (recur (inc i) (+ a (/ 1 (inc (rem i 10))))) a)))
