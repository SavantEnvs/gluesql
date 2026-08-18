SELECT *
FROM (
    SELECT *
    FROM InnerTable
) AS InlineView
Join OuterTable ON InlineView.id = OuterTable.id