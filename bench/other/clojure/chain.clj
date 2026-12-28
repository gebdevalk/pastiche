(println (loop [k 0 t 0.0]
  (if (< k 100)
    (recur (inc k) (+ t (double (transduce (comp (map (fn [x] (* x 0.5))) (map (fn [y] (* y y)))) + 0.0 (range 100000)))))
    t)))
