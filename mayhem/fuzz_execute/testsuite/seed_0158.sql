SELECT * FROM (
    SELECT *
    FROM InnerTable
    ORDER BY id desc
) AS InlineView