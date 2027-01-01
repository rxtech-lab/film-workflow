# Require exactly one host report for the bytes being promoted.
length == 1 and (.[0] |
  .sha256 == $sha and .productionVerification == true and .installed == true
  and .nativePicker == true and .attached == true and .playable == true
  and .cancelled == true and .restart == true and .accountChange == true
  and .disconnect == true)
