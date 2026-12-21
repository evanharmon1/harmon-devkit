# reopened-epoch-old-clean-round-cannot-confirm

harmon-devkit#1008: a directive redirected the run back into review after
1 clean round(s) at the current head, opening review epoch 2. The
earlier epoch's rounds keep their numbering, the cap and the min_rounds floor
(rounds_counted stays cumulative), but they cannot be the deciding round or
confirm one: the reopened stage advances only on fresh evidence.
