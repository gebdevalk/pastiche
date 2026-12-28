(defn work ^long [^long n]
  (let [b (byte-array n)]
    (loop [i 2 c 0]
      (if (< i n)
        (if (zero? (aget b i))
          (do (loop [j (* i i)] (when (< j n) (aset b j (byte 1)) (recur (+ j i)))) (recur (inc i) (inc c)))
          (recur (inc i) c))
        c))))
(println (work 5000000))
