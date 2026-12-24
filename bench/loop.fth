\ dispatch-heavy: a tight arithmetic loop through a quotation
0 <box> :> acc
10000000 acc '( acc |  acc unbox 3 + 7 * 1000003 mod acc set-box ) curry times
acc unbox .
