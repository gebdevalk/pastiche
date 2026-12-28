(defn steps ^long [^long n] (loop [n n c 0] (if (== n 1) c (recur (if (even? n) (quot n 2) (+ (* n 3) 1)) (inc c)))))
(println (loop [i 1 b 0] (if (< i 1000000) (recur (inc i) (max b (steps i))) b)))
