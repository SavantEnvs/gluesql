SELECT * FROM NullIdx
WHERE
    flag = False
    AND id * 2 > 6
    AND (date = DATE '2030-03-01' AND flag != True);