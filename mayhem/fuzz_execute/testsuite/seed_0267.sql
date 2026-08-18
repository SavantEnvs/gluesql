SELECT id, date, flag FROM NullIdx
WHERE
    date < DATE '2040-12-24'
    AND flag = false;