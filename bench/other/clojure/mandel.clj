(defn iter ^long [^double cr ^double ci]
  (loop [x 0.0 y 0.0 n 0]
    (if (and (< n 100) (< (+ (* x x) (* y y)) 4.0))
      (recur (+ (- (* x x) (* y y)) cr) (+ (* 2.0 x y) ci) (inc n))
      n)))
(let [s 300]
  (println (loop [j 0 t 0]
    (if (< j s)
      (recur (inc j) (long (loop [i 0 t t] (if (< i s) (recur (inc i) (+ t (iter (- (/ (* i 2.5) s) 2.0) (- (/ (* j 2.5) s) 1.25)))) t))))
      t))))
