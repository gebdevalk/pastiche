(let [m (loop [i 0 m {}] (if (< i 500000) (recur (inc i) (assoc m (rem i 1000) i)) m))]
  (println (loop [i 0 s 0] (if (< i 500000) (recur (inc i) (+ s (long (get m (rem i 1000))))) s))))
