---- MODULE MPSCReplay ----
EXTENDS MPSCLog, TLC

VARIABLE n

rvars == <<vars, n>>

SnapshotInv == n \in 0..41
Snapshot == <<n, head, tail, seq[0], seq[1], x, y>>

rInit == /\ Init
         /\ n = 0
rNext == /\ n < 41
         /\ CASE n + 1 \in 1..3   -> PStep(1)
              [] n + 1 \in 4..9   -> PStep(2)
              [] n + 1 = 10       -> /\ ~CanRead
                                      /\ UNCHANGED vars
              [] n + 1 \in 11..13 -> PStep(1)
              [] n + 1 \in 14..17 -> CStep
              [] n + 1 \in 18..23 -> PStep(1)
              [] n + 1 \in 24..27 -> CStep
              [] n + 1 \in 28..33 -> PStep(2)
              [] n + 1 \in 34..41 -> CStep
         /\ n' = n + 1

rFinish == /\ n = 41
           /\ Done
           /\ UNCHANGED rvars

rSpec == rInit /\ [][rNext \/ rFinish]_rvars

PrintSnapshot == /\ n \in 0..41
                 /\ IF n \in {9, 10, 13, 17, 23, 27, 33, 37, 41}
                    THEN PrintT(Snapshot)
                    ELSE TRUE
====
