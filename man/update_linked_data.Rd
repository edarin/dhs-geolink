\name{update_linked_data}
\alias{update_linked_data}
\title{Update linked data}
\usage{
update_linked_data(daily_master, new_rows)
}
\arguments{
\item{daily_master}{Existing daily master data frame.}

\item{new_rows}{New rows with the same column structure as
\code{daily_master}.}
}
\value{
Updated daily master data frame.
}
\description{
Append new linked observations to an existing daily master table.
}
