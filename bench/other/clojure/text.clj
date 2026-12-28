(println (loop [i 0 s 0] (if (< i 500000) (recur (inc i) (+ s (.length (str "item " i " x")))) s)))
