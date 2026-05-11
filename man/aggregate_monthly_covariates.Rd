\name{aggregate_monthly_covariates}
\alias{aggregate_monthly_covariates}
\title{Aggregate monthly covariates}
\usage{
aggregate_monthly_covariates(daily_master)
}
\arguments{
\item{daily_master}{A data frame that includes at least \code{cluster_id},
\code{date}, \code{variable_name}, and \code{value} columns.}
}
\value{
A data frame with month-level summary statistics by cluster and variable.
}
\description{
Aggregate daily linked covariates to month level.
}
