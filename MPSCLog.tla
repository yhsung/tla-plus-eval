---- MODULE MPSCLog ----
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS P, Capacity, PerProducer, UnsafeRead

ASSUME /\ P # {}
       /\ IsFiniteSet(P)
       /\ Capacity >= 2
       /\ PerProducer >= 1

VARIABLES head, tail, seq, a, b, phase, ticket, issued,
          cphase, x, y, accepted, delivered

vars == <<head, tail, seq, a, b, phase, ticket, issued,
          cphase, x, y, accepted, delivered>>

IDs == { (p-1) * PerProducer + k : p \in P, k \in 1..PerProducer }

Slot(t) == t % Capacity

CanRead == IF UnsafeRead THEN head < tail
           ELSE seq[Slot(head)] = head + 1

Owner(p) == phase[p] \in {"writeA", "writeB", "publish"}
Owners == {p \in P : Owner(p)}
OwnerSet == {ticket[p] : p \in Owners}

Init == /\ head = 0
        /\ tail = 0
        /\ seq = [i \in 0..Capacity-1 |-> i]
        /\ a = [i \in 0..Capacity-1 |-> 0]
        /\ b = [i \in 0..Capacity-1 |-> 0]
        /\ phase = [p \in P |-> "load"]
        /\ ticket = [p \in P |-> 0]
        /\ issued = [p \in P |-> 0]
        /\ cphase = "poll"
        /\ x = 0
        /\ y = 0
        /\ accepted = <<>>
        /\ delivered = <<>>

Load(p) == /\ phase[p] = "load"
           /\ issued[p] < PerProducer
           /\ seq[Slot(tail)] = tail
           /\ ticket' = [ticket EXCEPT ![p] = tail]
           /\ phase' = [phase EXCEPT ![p] = "check"]
           /\ UNCHANGED <<head, tail, seq, a, b, issued,
                          cphase, x, y, accepted, delivered>>

Check(p) == /\ phase[p] = "check"
            /\ IF seq[Slot(ticket[p])] = ticket[p]
               THEN phase' = [phase EXCEPT ![p] = "cas"]
               ELSE phase' = [phase EXCEPT ![p] = "load"]
            /\ UNCHANGED <<head, tail, seq, a, b, ticket, issued,
                           cphase, x, y, accepted, delivered>>

CAS(p) == /\ phase[p] = "cas"
          /\ \/ /\ tail = ticket[p]
                /\ tail' = tail + 1
                /\ issued' = [issued EXCEPT ![p] = issued[p] + 1]
                /\ accepted' = accepted \o <<(p-1)*PerProducer + issued[p] + 1>>
                /\ phase' = [phase EXCEPT ![p] = "writeA"]
             \/ /\ tail # ticket[p]
                /\ phase' = [phase EXCEPT ![p] = "load"]
                /\ tail' = tail
                /\ issued' = issued
                /\ accepted' = accepted
          /\ UNCHANGED <<head, seq, a, b, ticket,
                         cphase, x, y, delivered>>

WriteA(p) == /\ phase[p] = "writeA"
             /\ a' = [a EXCEPT ![Slot(ticket[p])] = (p-1)*PerProducer + issued[p]]
             /\ phase' = [phase EXCEPT ![p] = "writeB"]
             /\ UNCHANGED <<head, tail, seq, b, ticket, issued,
                            cphase, x, y, accepted, delivered>>

WriteB(p) == /\ phase[p] = "writeB"
             /\ b' = [b EXCEPT ![Slot(ticket[p])] = (p-1)*PerProducer + issued[p]]
             /\ phase' = [phase EXCEPT ![p] = "publish"]
             /\ UNCHANGED <<head, tail, seq, a, ticket, issued,
                            cphase, x, y, accepted, delivered>>

Publish(p) == /\ phase[p] = "publish"
              /\ seq' = [seq EXCEPT ![Slot(ticket[p])] = ticket[p] + 1]
              /\ phase' = [phase EXCEPT ![p] = "load"]
              /\ UNCHANGED <<head, tail, a, b, ticket, issued,
                             cphase, x, y, accepted, delivered>>

PStep(p) == Load(p) \/ Check(p) \/ CAS(p) \/ WriteA(p) \/ WriteB(p) \/ Publish(p)

Poll == /\ cphase = "poll"
        /\ CanRead
        /\ cphase' = "readA"
        /\ UNCHANGED <<head, tail, seq, a, b, phase, ticket, issued,
                        x, y, accepted, delivered>>

ReadA == /\ cphase = "readA"
         /\ x' = a[Slot(head)]
         /\ cphase' = "readB"
         /\ UNCHANGED <<head, tail, seq, a, b, phase, ticket, issued,
                        y, accepted, delivered>>

ReadB == /\ cphase = "readB"
         /\ y' = b[Slot(head)]
         /\ cphase' = "release"
         /\ UNCHANGED <<head, tail, seq, a, b, phase, ticket, issued,
                        x, accepted, delivered>>

Release == /\ cphase = "release"
           /\ delivered' = delivered \o <<<<x, y>>>>
           /\ seq' = [seq EXCEPT ![Slot(head)] = head + Capacity]
           /\ head' = head + 1
           /\ cphase' = "poll"
           /\ UNCHANGED <<tail, a, b, phase, ticket, issued, x, y, accepted>>

CStep == Poll \/ ReadA \/ ReadB \/ Release

Done == /\ \A p \in P : /\ issued[p] = PerProducer
                        /\ phase[p] = "load"
        /\ head = tail
        /\ cphase = "poll"

Finish == /\ Done
          /\ UNCHANGED vars

Next == (\E p \in P : PStep(p)) \/ CStep \/ Finish

FairSpec == /\ Init
            /\ [][Next]_vars
            /\ \A p \in P : WF_vars(PStep(p))
            /\ WF_vars(CStep)

SafetySpec == Init /\ [][Next]_vars


EventuallyDrained == <>Done

CorrectType == \A i \in 0..Capacity-1 :
                /\ seq[i] \in Nat
                /\ a[i] \in ({0} \cup IDs)
                /\ b[i] \in ({0} \cup IDs)

TypeOK == /\ head \in Nat
          /\ tail \in Nat
          /\ seq \in [0..Capacity-1 -> Nat]
          /\ a \in [0..Capacity-1 -> Nat]
          /\ b \in [0..Capacity-1 -> Nat]
          /\ CorrectType
          /\ phase \in [P -> {"load", "check", "cas", "writeA", "writeB", "publish"}]
          /\ ticket \in [P -> Nat]
          /\ issued \in [P -> 0..PerProducer]
          /\ cphase \in {"poll", "readA", "readB", "release"}
          /\ x \in ({0} \cup IDs)
          /\ y \in ({0} \cup IDs)
          /\ accepted \in Seq(IDs)
          /\ delivered \in Seq(({0} \cup IDs) \X ({0} \cup IDs))

Bounded == /\ head <= tail
           /\ tail <= head + Capacity
           /\ tail = Len(accepted)
           /\ head = Len(delivered)

ExclusiveAccess == /\ IsFiniteSet(Owners)
                   /\ Cardinality(OwnerSet) = Cardinality(Owners)
                   /\ \A p \in Owners : /\ head <= ticket[p]
                                        /\ ticket[p] < tail
                   /\ (cphase \in {"readA", "readB", "release"} =>
                       /\ \A p \in Owners : Slot(ticket[p]) # Slot(head))

LiveSlots == \A t \in head..tail-1 :
               \/ /\ seq[Slot(t)] = t
                  /\ Cardinality({p \in Owners : ticket[p] = t}) = 1
               \/ /\ seq[Slot(t)] = t + 1
                  /\ t + 1 <= Len(accepted)
                  /\ a[Slot(t)] = accepted[t+1]
                  /\ b[Slot(t)] = accepted[t+1]
                  /\ \A p \in Owners : ticket[p] # t

FIFO == /\ Len(delivered) <= Len(accepted)
        /\ \A j \in 1..Len(delivered) :
           delivered[j] = <<accepted[j], accepted[j]>>
====
