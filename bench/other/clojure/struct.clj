(defrecord P [^long x ^long y])
(println (loop [i 0 s 0] (if (< i 2000000) (let [p (P. i 2)] (recur (inc i) (+ s (.x ^user.P p) (.y ^user.P p)))) s)))
