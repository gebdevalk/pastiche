(defn work [] (transduce (comp (map #(* 2 %)) (filter #(zero? (rem % 3)))) + 0 (range 100000)))
(dotimes [_ 10] (work))
(println (work))
